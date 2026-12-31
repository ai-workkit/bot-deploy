// monitor는 tests/temporal-monitor.sh가 경보를 울리는 데 쓰는 워커 겸 클라이언트다.
// 큐 하나를 받으며 SDK 지표를 :9090/metrics에 내고, -load를 주면 성공, 실패, 시간 초과로 끝나는 워크플로를 계속 시작한다.
// 나머지 플래그는 밀리는 큐를 하나씩 만든다.
// 지표 설정은 docs/design/temporal.md 「워커가 맞출 것」의 예시이기도 하다.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/uber-go/tally/v4"
	"github.com/uber-go/tally/v4/prometheus"
	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	sdktally "go.temporal.io/sdk/contrib/tally"
	"go.temporal.io/sdk/temporal"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
)

// options는 이 프로세스가 만들 상황이다. 빈 값이면 만들지 않는다.
type options struct {
	queue, abandon, abandonActivities, slow, repeat string
	load                                            bool
}

func main() {
	address := flag.String("address", "", "Temporal frontend 주소")
	serverName := flag.String("server-name", "", "frontend 인증서의 이름")
	tlsDir := flag.String("tls", "", "워커의 tls.crt, tls.key, ca.crt가 있는 폴더")
	starterTLS := flag.String("starter-tls", "", "워크플로를 시작하는 쪽의 인증서 폴더")
	namespace := flag.String("namespace", "", "이미 있는 네임스페이스")
	var o options
	flag.StringVar(&o.queue, "queue", "", "이 워커가 받을 큐")
	flag.BoolVar(&o.load, "load", false, "이 큐에 워크플로를 계속 시작")
	flag.StringVar(&o.abandon, "abandon", "", "받는 워커 없이 워크플로 3개를 남길 큐")
	flag.StringVar(&o.abandonActivities, "abandon-activities", "", "받는 워커 없이 활동 3개를 남길 큐")
	flag.StringVar(&o.slow, "slow", "", "20초 걸리는 활동 60개를 한 번에 하나씩 처리할 큐")
	flag.StringVar(&o.repeat, "repeat", "", "쉬지 않고 다시 시작할 워크플로 ID들. 쉼표로 나눔")
	flag.Parse()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, *address, *serverName, *tlsDir, *starterTLS, *namespace, o); err != nil {
		log.Fatal(err)
	}
}

func run(ctx context.Context, address, serverName, tlsDir, starterTLS, namespace string, o options) error {
	tlsConfig, err := loadTLS(tlsDir, serverName)
	if err != nil {
		return err
	}
	metrics, err := metricsHandler("0.0.0.0:9090")
	if err != nil {
		return err
	}
	c, err := client.DialContext(ctx, client.Options{
		HostPort: address, Namespace: namespace, MetricsHandler: metrics,
		ConnectionOptions: client.ConnectionOptions{TLS: tlsConfig},
	})
	if err != nil {
		return err
	}
	defer c.Close()
	// 서버의 역할이 나뉘어 있어 시작은 다른 인증서로 함. SDK 지표는 워커의 것만 냄
	starterConfig, err := loadTLS(starterTLS, serverName)
	if err != nil {
		return err
	}
	starter, err := client.DialContext(ctx, client.Options{
		HostPort: address, Namespace: namespace, ConnectionOptions: client.ConnectionOptions{TLS: starterConfig},
	})
	if err != nil {
		return err
	}
	defer starter.Close()

	w := worker.New(c, o.queue, worker.Options{})
	w.RegisterWorkflowWithOptions(flow, workflow.RegisterOptions{Name: "flow"})
	w.RegisterWorkflowWithOptions(fanOut, workflow.RegisterOptions{Name: "fan-out"})
	w.RegisterActivityWithOptions(work, activity.RegisterOptions{Name: "work"})
	w.RegisterActivityWithOptions(hold, activity.RegisterOptions{Name: "hold"})
	if err := w.Start(); err != nil {
		return err
	}
	defer w.Stop()

	fan := func(queue string, count int, each time.Duration) error {
		_, err := starter.ExecuteWorkflow(ctx, client.StartWorkflowOptions{TaskQueue: o.queue}, "fan-out", queue, count, each)
		return err
	}
	if o.abandonActivities != "" {
		if err := fan(o.abandonActivities, 3, 0); err != nil {
			return err
		}
	}
	if o.slow != "" {
		slow := worker.New(c, o.slow, worker.Options{MaxConcurrentActivityExecutionSize: 1, DisableWorkflowWorker: true})
		slow.RegisterActivityWithOptions(hold, activity.RegisterOptions{Name: "hold"})
		if err := slow.Start(); err != nil {
			return err
		}
		defer slow.Stop()
		if err := fan(o.slow, 60, 20*time.Second); err != nil {
			return err
		}
	}
	if o.abandon != "" {
		for range 3 {
			if _, err := starter.ExecuteWorkflow(ctx, client.StartWorkflowOptions{TaskQueue: o.abandon}, "flow", "ok"); err != nil {
				return err
			}
		}
	}
	for id := range strings.SplitSeq(o.repeat, ",") {
		if id == "" {
			continue
		}
		go func() {
			for ctx.Err() == nil {
				handle, err := starter.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: id, TaskQueue: o.queue}, "flow", "ok")
				if err == nil {
					err = handle.Get(ctx, nil)
				}
				if err != nil && ctx.Err() == nil {
					log.Printf("%s: %v", id, err)
					time.Sleep(time.Second)
				}
			}
		}()
	}
	every := time.NewTicker(time.Second)
	defer every.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-every.C:
		}
		if !o.load {
			continue
		}
		for _, kind := range []string{"ok", "fail", "hang"} {
			startCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			options := client.StartWorkflowOptions{TaskQueue: o.queue, WorkflowExecutionTimeout: 10 * time.Second}
			// 테스트가 DB를 멈추면 시작 요청이 실패함. 그 오류가 경보의 대상이라 계속 보냄
			if _, err := starter.ExecuteWorkflow(startCtx, options, "flow", kind); err != nil {
				log.Printf("시작 실패: %v", err)
			}
			cancel()
		}
	}
}

func flow(ctx workflow.Context, kind string) error {
	if kind == "hang" {
		return workflow.Sleep(ctx, time.Hour)
	}
	ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
		StartToCloseTimeout: 5 * time.Second, RetryPolicy: &temporal.RetryPolicy{MaximumAttempts: 1},
		// 기본값은 같은 워커가 큐를 거치지 않고 바로 실행해 서버의 스케줄 대기 지표에 남지 않음
		DisableEagerExecution: true,
	})
	return workflow.ExecuteActivity(ctx, "work", kind).Get(ctx, nil)
}

// fanOut은 활동 count개를 queue에 한꺼번에 넣고 모두 끝나기를 기다린다.
func fanOut(ctx workflow.Context, queue string, count int, each time.Duration) error {
	ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
		TaskQueue: queue, StartToCloseTimeout: time.Minute, DisableEagerExecution: true,
	})
	running := make([]workflow.Future, count)
	for i := range running {
		running[i] = workflow.ExecuteActivity(ctx, "hold", each)
	}
	for _, f := range running {
		if err := f.Get(ctx, nil); err != nil {
			return err
		}
	}
	return nil
}

func hold(ctx context.Context, each time.Duration) error {
	select {
	case <-time.After(each):
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func work(_ context.Context, kind string) error {
	if kind == "fail" {
		return errors.New("테스트가 낸 실패")
	}
	return nil
}

// metricsHandler는 이름을 Prometheus 관례(_total, _seconds)로 맞추고 라벨 값의 -를 그대로 둔다.
// SDK의 PrometheusSanitizeOptions는 -를 _로 바꿔 큐 이름이 봇 그룹 이름과 달라진다.
func metricsHandler(address string) (client.MetricsHandler, error) {
	reporter, err := prometheus.Configuration{ListenAddress: address, TimerType: "histogram"}.NewReporter(
		prometheus.ConfigurationOptions{OnError: func(err error) { log.Printf("지표 등록: %v", err) }})
	if err != nil {
		return nil, err
	}
	sanitize := sdktally.PrometheusSanitizeOptions
	sanitize.ValueCharacters.Characters = []rune{'_', '-'}
	scope, _ := tally.NewRootScope(tally.ScopeOptions{
		CachedReporter: reporter, Separator: prometheus.DefaultSeparator, SanitizeOptions: &sanitize,
	}, time.Second)
	return sdktally.NewMetricsHandler(sdktally.NewPrometheusNamingScope(scope)), nil
}

func loadTLS(dir, serverName string) (*tls.Config, error) {
	cert, err := tls.LoadX509KeyPair(filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key"))
	if err != nil {
		return nil, err
	}
	ca, err := os.ReadFile(filepath.Join(dir, "ca.crt"))
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return nil, errors.New("ca.crt에 인증서가 없음")
	}
	return &tls.Config{Certificates: []tls.Certificate{cert}, RootCAs: pool, ServerName: serverName}, nil
}
