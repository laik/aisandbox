#!/usr/bin/env bash
# Identity Manager (PR #13) 构建 → 发布 → 部署 → 验证 全流程脚本
# 可分段执行：bash build-publish-deploy-verify.sh <build|publish|deploy|verify|all>
#
# 主机约定:
#   BUILD_HOST  192.168.5.190  构建机 (x86_64 + Go, GOTOOLCHAIN=auto 拉 1.26)
#   VM01        192.168.5.221  打镜像 + registry(:5000, plain-http) + k8s 节点
#   VM02        192.168.5.222  k8s 节点
#   本机        kubectl (context k8s-221)
set -euo pipefail

STAGE=${1:-all}
BUILD_HOST=${BUILD_HOST:-root@192.168.5.190}
VM01=${VM01:-root@192.168.5.221}
VM02=${VM02:-root@192.168.5.222}
NS=openshell
STS=openshell
IMAGE_TAG=${IMAGE_TAG:-im-1}
REPO=192.168.5.221:5000/openshell-credential-bridge-go
SRC=${SRC:-/tmp/ocb}                 # 本地源码目录 (feat/identity-manager 分支)
ADMIN_PORT=${ADMIN_PORT:-19092}      # 本机 port-forward 端口
BRANCH=${BRANCH:-feat/identity-manager}

build() {
  echo "== [1/4] 在 $BUILD_HOST 上构建 =="
  tar czf /tmp/ocb-im.tgz --exclude .git -C "$SRC" . 2>/dev/null
  scp -q /tmp/ocb-im.tgz "$BUILD_HOST":/tmp/
  ssh "$BUILD_HOST" 'cd /tmp && rm -rf ocb-im && mkdir ocb-im && tar xzf ocb-im.tgz -C ocb-im \
    && cd ocb-im && PATH=/usr/local/go/bin:$PATH GOTOOLCHAIN=auto CGO_ENABLED=1 \
       go build -o /tmp/bridge-im-amd64 ./cmd/driver && ls -la /tmp/bridge-im-amd64'
  scp -q "$BUILD_HOST":/tmp/bridge-im-amd64 /tmp/
  scp -q /tmp/bridge-im-amd64 "$VM01":/tmp/
  echo "   二进制 md5: $(md5 -q /tmp/bridge-im-amd64 2>/dev/null || md5sum /tmp/bridge-im-amd64 | cut -d' ' -f1)"
}

publish() {
  echo "== [2/4] 在 $VM01 打镜像并发布 =="
  # 注意: 手拼镜像必须同步 rootfs.diff_ids, 否则 containerd 复用旧 snapshot
  ssh "$VM01" "set -e; cd /tmp/memimg2 \
    && cp /tmp/bridge-im-amd64 layer/usr/local/bin/openshell-vault-bridge \
    && chmod 755 layer/usr/local/bin/openshell-vault-bridge \
    && rm -f layer.tar layer.tar.gz && tar -C layer -cf layer.tar . && gzip -c layer.tar > layer.tar.gz \
    && python3 -c \"
import json,hashlib
h=hashlib.sha256(open('layer.tar','rb').read()).hexdigest()
c=json.load(open('config.json')); c['rootfs']['diff_ids']=['sha256:'+h]
json.dump(c,open('config.json','w'))
m=json.load(open('manifest.json')); m[0]['RepoTags']=['$REPO:$IMAGE_TAG']
json.dump(m,open('manifest.json','w'))
print('   diff_id:',h[:16])\" \
    && tar cf /tmp/ocb-im-oci.tar config.json layer.tar.gz manifest.json"
  # 发布到 registry (docker manifest v2, plain-http)
  ssh "$VM01" "set -e; cd /tmp/memimg2; R=http://192.168.5.221:5000; N=openshell-credential-bridge-go
    LD=\$(sha256sum layer.tar.gz | cut -d' ' -f1); LS=\$(stat -c%s layer.tar.gz)
    CD=\$(sha256sum config.json | cut -d' ' -f1); CS=\$(stat -c%s config.json)
    up(){ curl -s -D- -o/dev/null -X POST \$R/v2/\$N/blobs/uploads/ | grep -i '^location:' | tr -d '\r' | awk '{print \$2}'; }
    L=\$(up); curl -s -X PUT \"\$L&digest=sha256:\$LD\" --data-binary @layer.tar.gz -H 'Content-Type: application/octet-stream' -o /dev/null -w 'layer:%{http_code} '
    C=\$(up); curl -s -X PUT \"\$C&digest=sha256:\$CD\" --data-binary @config.json -H 'Content-Type: application/octet-stream' -o /dev/null -w 'config:%{http_code} '
    python3 -c \"
import json
ld,ls_,cd,cs='\$LD',\$LS,'\$(echo)\$CD',\$CS
m={'schemaVersion':2,'mediaType':'application/vnd.docker.distribution.manifest.v2+json',
'config':{'mediaType':'application/vnd.docker.container.image.v1+json','size':cs,'digest':'sha256:'+cd},
'layers':[{'mediaType':'application/vnd.docker.image.rootfs.diff.tar.gzip','size':ls_,'digest':'sha256:'+ld}]}
open('mv2.json','w').write(json.dumps(m))\"
    curl -s -X PUT \$R/v2/\$N/manifests/$IMAGE_TAG -H 'Content-Type: application/vnd.docker.distribution.manifest.v2+json' --data-binary @mv2.json -o /dev/null -w 'manifest:%{http_code}\n'"
  # CRI 拉取路径被 hosts.toml 强制 https 搞坏, 直接 import 到两节点
  scp -q "$VM01":/tmp/ocb-im-oci.tar /tmp/ && scp -q /tmp/ocb-im-oci.tar "$VM02":/tmp/
  for h in "$VM01" "$VM02"; do
    ssh "$h" "ctr -n k8s.io images import --digests /tmp/ocb-im-oci.tar 2>&1 | tail -1"
  done
}

deploy() {
  echo "== [3/4] 部署 =="
  kubectl -n "$NS" patch sts "$STS" --type=json -p="[
    {\"op\":\"replace\",\"path\":\"/spec/template/spec/initContainers/0/image\",\"value\":\"$REPO:$IMAGE_TAG\"},
    {\"op\":\"replace\",\"path\":\"/spec/template/spec/initContainers/1/image\",\"value\":\"$REPO:$IMAGE_TAG\"}]"
  kubectl -n "$NS" delete pod "$STS-0" --wait=false
  sleep 60
  kubectl get pod "$STS-0" -n "$NS"
  kubectl logs "$STS-0" -n "$NS" -c openshell-gateway --since=2m 2>&1 | grep -iE 'tenant management|driver ready' | head -2
}

verify() {
  echo "== [4/4] 功能验证 (需要 demo 租户: TENANT_PREFIX=demo bash ../vault-multitenant/setup.sh) =="
  local A="http://127.0.0.1:$ADMIN_PORT"
  (timeout 300 kubectl -n "$NS" port-forward "pod/$STS-0" "$ADMIN_PORT:9092" >/dev/null 2>&1 &)
  sleep 4
  echo "-- 1. PUT 3 租户 (期望 204) --"
  curl -s -X PUT "$A/api/v1/tenants" --data-binary @../vault-multitenant/config.json -w "%{http_code}\n"
  sleep 3
  echo "-- 2. 内存值 (期望 3 租户各 2 key) --"
  curl -s "$A/api/v1/values" | python3 -m json.tool
  echo "-- 3. DELETE 一个租户 (期望 204, values 少一个) --"
  curl -s -X DELETE "$A/api/v1/tenants/demo-rt-2" -w "%{http_code}\n"; sleep 1
  curl -s "$A/api/v1/values" | python3 -c 'import json,sys; print("   after:", sorted(json.load(sys.stdin).keys()))'
  echo "-- 4. 重新 PUT 恢复 (期望 204, 值回来) --"
  curl -s -X PUT "$A/api/v1/tenants" --data-binary @../vault-multitenant/config.json -w "%{http_code}\n"; sleep 3
  curl -s "$A/api/v1/values" | python3 -c 'import json,sys; print("   restored:", sorted(json.load(sys.stdin).keys()))'
  echo "-- 5. 非法输入 (期望 400) --"
  echo '[{"namespace":"x","sa":"s","mapping":[{"key":"k","path":"/etc/passwd","rotation":"1s"}]}]' \
    | curl -s -X PUT "$A/api/v1/tenants" --data-binary @- -o /dev/null -w "%{http_code}\n"
  echo "-- 6. token 脱敏 (期望 False) --"
  curl -s "$A/api/v1/tenants" | python3 -c 'import json,sys; print("   token in response:", any("token" in t for t in json.load(sys.stdin)))'
  pkill -f "port-forward pod/$STS-0" 2>/dev/null || true
}

case "$STAGE" in
  build) build ;;
  publish) publish ;;
  deploy) deploy ;;
  verify) verify ;;
  all) build; publish; deploy; verify ;;
esac