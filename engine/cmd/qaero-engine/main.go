package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"qaero.nvim/engine/internal/app"
	"qaero.nvim/engine/internal/rpc"
)

func main() {
	showVersion := flag.Bool("version", false, "print engine version and protocol info")
	flag.Parse()

	if *showVersion {
		fmt.Printf("qaero-engine %s (protocol %s, commit %s, built %s)\n",
			app.Version, rpc.ProtocolVersion, app.Commit, app.BuildDate)
		return
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	engine := app.New(os.Stdin, os.Stdout, os.Stderr)
	if err := engine.Serve(ctx); err != nil {
		fmt.Fprintf(os.Stderr, "[qaero-engine] fatal error: %v\n", err)
		os.Exit(1)
	}
}
