package config

import (
	"fmt"
	"os"

	yaml "go.yaml.in/yaml/v3"
)

const DefaultMaxLogLines = 1000

type ProcessType string

const (
	ProcessTypeService ProcessType = "service"
	ProcessTypeOneshot ProcessType = "oneshot"
)

type ProcessConfig struct {
	Name             string      `yaml:"name"`
	Type             ProcessType `yaml:"type,omitempty"`
	RestartOnFailure bool        `yaml:"restart_on_failure,omitempty"`
	Command          []string    `yaml:"command"`
	Dir              string      `yaml:"dir"`
	LogFile          string      `yaml:"log_file,omitempty"`
	EnvFile          string      `yaml:"env_file,omitempty"`
	Watch            bool        `yaml:"watch,omitempty"`
	ProbePorts       []int       `yaml:"probe_ports,omitempty"`
}

type Link struct {
	Name string `yaml:"name"`
	URL  string `yaml:"url"`
}

type Configuration struct {
	Processes   []ProcessConfig `yaml:"processes"`
	MaxLogLines int             `yaml:"max_log_lines,omitempty"`
	Server      string          `yaml:"server,omitempty"`
	Links       []Link          `yaml:"links,omitempty"`
}

func Read(path string) (*Configuration, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read config: %w", err)
	}
	cfg := &Configuration{}
	if err := yaml.Unmarshal(data, cfg); err != nil {
		return nil, fmt.Errorf("parse config: %w", err)
	}
	if cfg.MaxLogLines <= 0 {
		cfg.MaxLogLines = DefaultMaxLogLines
	}
	for i := range cfg.Processes {
		p := &cfg.Processes[i]
		switch p.Type {
		case "":
			p.Type = ProcessTypeService
		case ProcessTypeService, ProcessTypeOneshot:
		default:
			return nil, fmt.Errorf("process %q: unknown type %q", p.Name, p.Type)
		}
	}
	return cfg, nil
}
