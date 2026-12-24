package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/spf13/cobra"
	"google.golang.org/grpc"

	"go.f110.dev/ProcessManagerBar/go/internal/config"
	"go.f110.dev/ProcessManagerBar/go/internal/process"
	"go.f110.dev/ProcessManagerBar/go/internal/socket"
	"go.f110.dev/ProcessManagerBar/proto"
)

func processManager() error {
	var confFile string
	cmd := &cobra.Command{
		Use:   "process-manager",
		Short: "Run and manage processes defined in a configuration file",
		RunE: func(cmd *cobra.Command, _ []string) error {
			if confFile == "" {
				return errors.New("--conf is required")
			}
			cfg, err := config.Read(confFile)
			if err != nil {
				return err
			}

			socketPath, err := socket.Path()
			if err != nil {
				return err
			}
			ln, err := socket.Listen(socketPath)
			if err != nil {
				return err
			}
			defer ln.Close()

			lastRunPath, err := process.DefaultLastRunPath(confFile)
			if err != nil {
				return fmt.Errorf("locate last run times: %w", err)
			}
			mgr := process.NewManager(cfg, confFile, process.OpenLastRunStore(lastRunPath))
			log.SetOutput(io.MultiWriter(os.Stderr, mgr.SystemLogWriter()))

			grpcServer := grpc.NewServer()
			proto.RegisterProcessManagerServer(grpcServer, mgr)

			serverErrCh := make(chan error, 1)
			go func() {
				log.Printf("gRPC server listening on %s", socketPath)
				if err := grpcServer.Serve(ln); err != nil {
					serverErrCh <- err
				}
				close(serverErrCh)
			}()

			select {
			case <-cmd.Context().Done():
				log.Printf("shutting down")
			case err := <-serverErrCh:
				if err != nil {
					log.Printf("gRPC server error: %v", err)
				}
			}

			stopped := make(chan struct{})
			go func() {
				defer close(stopped)
				grpcServer.GracefulStop()
			}()
			select {
			case <-stopped:
			case <-time.After(5 * time.Second):
				log.Printf("force shutting down gRPC server")
				grpcServer.Stop()
			}
			mgr.StopAll()
			return nil
		},
	}
	cmd.Flags().StringVar(&confFile, "conf", "", "path to the configuration file")

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	return cmd.ExecuteContext(ctx)
}

func main() {
	if err := processManager(); err != nil {
		fmt.Fprintf(os.Stderr, "%+v\n", err)
		os.Exit(1)
	}
}
