// 多租户 Vault 验证：N 个 namespace × 同名 SA × 不同 Vault role。
// 每个租户用各自的 SA token 走 kubernetes auth 登录，按 mapping 读 KV v2，
// 值只放内存，按 rotation 周期刷新。配置将来可换成 pgsql，这里先读 JSON。
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	vault "github.com/hashicorp/vault/api"
	k8sauth "github.com/hashicorp/vault/api/auth/kubernetes"
)

type Entry struct {
	Key      string `json:"key"`
	Path     string `json:"path"` // 完整 /v1/... 路径
	Rotation string `json:"rotation"`

	rot time.Duration
}

type Tenant struct {
	Namespace string  `json:"namespace"`
	SA        string  `json:"sa"`
	Token     string  `json:"token"`
	Mapping   []Entry `json:"mapping"`
}

// Store 是"运行起来在内存中"的那份值。pgsql 只放配置，不放值。
type Store struct {
	mu   sync.RWMutex
	vals map[string]map[string]any // tenant -> key -> value
	seen map[string]time.Time
}

func (s *Store) Put(tenant, key string, v any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.vals[tenant] == nil {
		s.vals[tenant] = map[string]any{}
	}
	s.vals[tenant][key] = v
	s.seen[tenant] = time.Now()
}

func (s *Store) Snapshot() map[string]map[string]any {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := map[string]map[string]any{}
	for t, m := range s.vals {
		cp := map[string]any{}
		for k, v := range m {
			cp[k] = v
		}
		out[t] = cp
	}
	return out
}

// login 用租户自己的 SA token 走 kubernetes auth。返回带租户 token 的独立 client。
func login(ctx context.Context, t Tenant, addr string) (*vault.Client, error) {
	auth, err := k8sauth.NewKubernetesAuth(t.Namespace, // role 名 = namespace 名（每租户不同）
		k8sauth.WithServiceAccountToken(t.Token),
	)
	if err != nil {
		return nil, err
	}
	c, err := vault.NewClient(&vault.Config{Address: addr})
	if err != nil {
		return nil, err
	}
	secret, err := c.Auth().Login(ctx, auth)
	if err != nil {
		return nil, fmt.Errorf("login %s: %w", t.Namespace, err)
	}
	if secret == nil || secret.Auth == nil {
		return nil, fmt.Errorf("login %s: empty auth", t.Namespace)
	}
	c.SetToken(secret.Auth.ClientToken)
	return c, nil
}

// readKey 读 KV v2 并抽出 mapping 里的 key。路径带 /v1/ 前缀也接受。
func readKey(ctx context.Context, c *vault.Client, e Entry) (any, error) {
	p := strings.TrimPrefix(e.Path, "/v1/")
	sec, err := c.Logical().ReadWithContext(ctx, p)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", p, err)
	}
	if sec == nil {
		return nil, fmt.Errorf("read %s: not found", p)
	}
	// KV v2 信封: data.data.<key>；KV v1: data.<key>
	if d, ok := sec.Data["data"].(map[string]any); ok {
		v, ok := d[e.Key]
		if !ok {
			return nil, fmt.Errorf("%s: key %q missing", p, e.Key)
		}
		return v, nil
	}
	v, ok := sec.Data[e.Key]
	if !ok {
		return nil, fmt.Errorf("%s: key %q missing", p, e.Key)
	}
	return v, nil
}

func main() {
	cfgPath := flag.String("config", "config.json", "tenant config JSON")
	denyTest := flag.Bool("deny-test", true, "用租户1的client去读租户2的路径，验证role隔离")
	flag.Parse()

	raw, err := os.ReadFile(*cfgPath)
	if err != nil {
		log.Fatal(err)
	}
	var tenants []Tenant
	if err := json.Unmarshal(raw, &tenants); err != nil {
		log.Fatal(err)
	}
	for i := range tenants {
		for j := range tenants[i].Mapping {
			d, err := time.ParseDuration(tenants[i].Mapping[j].Rotation)
			if err != nil {
				log.Fatalf("tenant %s mapping %d: bad rotation %q", tenants[i].Namespace, j, tenants[i].Mapping[j].Rotation)
			}
			tenants[i].Mapping[j].rot = d
		}
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	addr := envOr("VAULT_ADDR", "http://10.103.125.108:8200")
	store := &Store{vals: map[string]map[string]any{}, seen: map[string]time.Time{}}
	clients := map[string]*vault.Client{}

	for _, t := range tenants {
		c, err := login(ctx, t, addr)
		if err != nil {
			log.Fatalf("tenant %s: %v", t.Namespace, err)
		}
		clients[t.Namespace] = c
		fmt.Printf("[login] %s sa=%s role=%s -> client_token ok\n", t.Namespace, t.SA, t.Namespace)

		for _, e := range t.Mapping {
			v, err := readKey(ctx, c, e)
			if err != nil {
				log.Fatalf("tenant %s: %v", t.Namespace, err)
			}
			store.Put(t.Namespace, e.Key, v)
			fmt.Printf("[read]  %s %s = %v\n", t.Namespace, e.Key, v)

			// rotation：按各自周期重读，值只更新内存
			go func(t Tenant, e Entry) {
				tk := time.NewTicker(e.rot)
				defer tk.Stop()
				for {
					select {
					case <-ctx.Done():
						return
					case <-tk.C:
						if v, err := readKey(ctx, clients[t.Namespace], e); err == nil {
							store.Put(t.Namespace, e.Key, v)
						}
					}
				}
			}(t, e)
		}
	}

	if *denyTest && len(tenants) >= 2 {
		victim := tenants[1].Mapping[0].Path
		_, err := readKey(ctx, clients[tenants[0].Namespace], Entry{Path: victim})
		if err != nil {
			fmt.Printf("[deny]  租户 %s 的 role 读租户 %s 的路径 -> 被拒: %v\n",
				tenants[0].Namespace, tenants[1].Namespace, firstLine(err.Error()))
		} else {
			fmt.Printf("[deny]  租户 %s 竟然读到了租户 %s 的路径!! role 隔离失效\n",
				tenants[0].Namespace, tenants[1].Namespace)
		}
	}

	// 快照循环：打印内存中的当前值（rotation 会改它）
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			fmt.Println("[bye]")
			return
		case <-tick.C:
			b, _ := json.MarshalIndent(store.Snapshot(), "", " ")
			fmt.Printf("[mem]   %s\n", b)
		}
	}
}

func firstLine(s string) string {
	if i := strings.IndexByte(s, '\n'); i > 0 {
		return s[:i]
	}
	return s
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}