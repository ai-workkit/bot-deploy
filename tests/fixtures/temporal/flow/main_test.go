package main

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"go.temporal.io/api/enums/v1"
	failurepb "go.temporal.io/api/failure/v1"
	historypb "go.temporal.io/api/history/v1"
	"go.temporal.io/api/serviceerror"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/log"
	"go.temporal.io/sdk/temporal"
	"google.golang.org/grpc"
)

const runID = "0190a0a0-0000-7000-8000-000000000001"

// server는 정한 차례대로 답하는 frontend다. 오류는 실제 서버처럼 serviceerror.ToStatus로 바꿔 보낸다.
type server struct {
	workflowservice.UnimplementedWorkflowServiceServer
	mu     sync.Mutex
	starts int
	waits  []string // 결과를 기다린 요청마다 실행 ID
	// 결과를 기다리는 요청의 답. 마지막 것을 되풀이한다
	answers []any // error, *historypb.HistoryEvent
}

func (s *server) GetSystemInfo(context.Context, *workflowservice.GetSystemInfoRequest) (*workflowservice.GetSystemInfoResponse, error) {
	return &workflowservice.GetSystemInfoResponse{}, nil
}

func (s *server) StartWorkflowExecution(context.Context, *workflowservice.StartWorkflowExecutionRequest) (*workflowservice.StartWorkflowExecutionResponse, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.starts++
	return &workflowservice.StartWorkflowExecutionResponse{RunId: runID, Started: true}, nil
}

func (s *server) GetWorkflowExecutionHistory(_ context.Context, r *workflowservice.GetWorkflowExecutionHistoryRequest) (*workflowservice.GetWorkflowExecutionHistoryResponse, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	answer := s.answers[min(len(s.waits), len(s.answers)-1)]
	s.waits = append(s.waits, r.Execution.RunId)
	if err, ok := answer.(error); ok {
		return nil, serviceerror.ToStatus(err).Err()
	}
	return &workflowservice.GetWorkflowExecutionHistoryResponse{
		History: &historypb.History{Events: []*historypb.HistoryEvent{answer.(*historypb.HistoryEvent)}},
	}, nil
}

// connectTimeout은 새 접속이 기한을 넘겼을 때 net 패키지가 내는 오류. Temporal 서버는 DB 접속의 이 오류를 그대로 돌려준다.
func connectTimeout(t *testing.T) error {
	t.Helper()
	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Second))
	defer cancel()
	_, err := (&net.Dialer{}).DialContext(ctx, "tcp", "127.0.0.1:5432")
	if err == nil || !strings.HasSuffix(err.Error(), "i/o timeout") {
		t.Fatalf("접속 오류 = %v", err)
	}
	return err
}

func completed() *historypb.HistoryEvent {
	return &historypb.HistoryEvent{
		EventType: enums.EVENT_TYPE_WORKFLOW_EXECUTION_COMPLETED,
		Attributes: &historypb.HistoryEvent_WorkflowExecutionCompletedEventAttributes{
			WorkflowExecutionCompletedEventAttributes: &historypb.WorkflowExecutionCompletedEventAttributes{},
		},
	}
}

func failed() *historypb.HistoryEvent {
	return &historypb.HistoryEvent{
		EventType: enums.EVENT_TYPE_WORKFLOW_EXECUTION_FAILED,
		Attributes: &historypb.HistoryEvent_WorkflowExecutionFailedEventAttributes{
			WorkflowExecutionFailedEventAttributes: &historypb.WorkflowExecutionFailedEventAttributes{Failure: &failurepb.Failure{
				Message:     "tick 실패",
				FailureInfo: &failurepb.Failure_ApplicationFailureInfo{ApplicationFailureInfo: &failurepb.ApplicationFailureInfo{}},
			}},
		},
	}
}

func timedOut() *historypb.HistoryEvent {
	return &historypb.HistoryEvent{
		EventType: enums.EVENT_TYPE_WORKFLOW_EXECUTION_TIMED_OUT,
		Attributes: &historypb.HistoryEvent_WorkflowExecutionTimedOutEventAttributes{
			WorkflowExecutionTimedOutEventAttributes: &historypb.WorkflowExecutionTimedOutEventAttributes{},
		},
	}
}

func TestStartAndWait(t *testing.T) {
	refused := connectTimeout(t)
	for _, tc := range []struct {
		name     string
		answers  []any
		waits    int // 결과를 기다린 요청 수. 0이면 세지 않음
		retries  int
		workflow bool   // 워크플로 자체의 실패
		err      string // 비어 있으면 완료
	}{
		{name: "서버의 DB 접속이 기한을 넘긴 뒤 완료", answers: []any{refused, refused, completed()}, waits: 3, retries: 2},
		{name: "서버 안의 기한을 넘긴 뒤 완료", answers: []any{context.DeadlineExceeded, completed()}, waits: 2, retries: 1},
		{name: "워크플로 실패", answers: []any{failed(), completed()}, waits: 1, workflow: true, err: "tick 실패"},
		{name: "워크플로 시간 초과", answers: []any{timedOut(), completed()}, waits: 1, workflow: true, err: "Workflow timeout"},
		{name: "접속 실패 뒤의 워크플로 실패", answers: []any{refused, failed(), completed()}, waits: 2, retries: 1, workflow: true, err: "tick 실패"},
		{name: "없는 실행", answers: []any{serviceerror.NewNotFound("workflow not found"), completed()}, waits: 1, err: "not found"},
		{name: "기한까지 접속하지 못함", answers: []any{refused}, retries: -1, err: "context deadline exceeded"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &server{answers: tc.answers}
			c := connect(t, s)
			records := captureStdout(t)
			ctx, cancel := context.WithTimeout(t.Context(), 3500*time.Millisecond)
			defer cancel()
			err := startAndWait(ctx, c, "short-1")
			if (err == nil) != (tc.err == "") || err != nil && !strings.Contains(err.Error(), tc.err) {
				t.Errorf("err = %v, want %q", err, tc.err)
			}
			if got := errors.As(err, new(*temporal.WorkflowExecutionError)); got != tc.workflow {
				t.Errorf("워크플로의 실패 = %v, want %v: %v", got, tc.workflow, err)
			}
			s.mu.Lock()
			defer s.mu.Unlock()
			if s.starts != 1 || tc.waits != 0 && len(s.waits) != tc.waits {
				t.Errorf("시작 %d번, 기다리기 %d번, want 1번, %d번", s.starts, len(s.waits), tc.waits)
			}
			for _, id := range s.waits {
				if id != runID {
					t.Errorf("기다린 실행 %q, want %q", id, runID)
				}
			}
			out := records()
			if n := strings.Count(out, " runs retry 결과 기다리기: "); tc.retries >= 0 && n != tc.retries || tc.retries < 0 && n == 0 {
				t.Errorf("다시 부른 기록 %d개, want %d개: %q", n, tc.retries, out)
			}
		})
	}
}

func connect(t *testing.T, s *server) client.Client {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	g := grpc.NewServer()
	workflowservice.RegisterWorkflowServiceServer(g, s)
	go func() { _ = g.Serve(listener) }()
	t.Cleanup(g.Stop)
	c, err := client.Dial(client.Options{HostPort: listener.Addr().String(), Namespace: "bot-runtime", Logger: log.NewStructuredLogger(slog.New(slog.DiscardHandler))})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(c.Close)
	return c
}

// captureStdout은 record가 남긴 줄을 읽는 함수를 준다.
func captureStdout(t *testing.T) func() string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "stdout")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stdout
	os.Stdout = f
	t.Cleanup(func() {
		os.Stdout = old
		_ = f.Close()
	})
	return func() string {
		out, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return string(out)
	}
}
