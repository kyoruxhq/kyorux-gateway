// Minimal go-pdk plugin for kyorux/test/go-plugin-e2e.sh (Kong/kong#14260, #68).
package main

import (
	"github.com/Kong/go-pdk"
	"github.com/Kong/go-pdk/server"
)

type Config struct {
	Message string
}

func New() interface{} { return &Config{} }

func (c Config) Access(kong *pdk.PDK) {
	kong.Response.SetHeader("x-go-hello", c.Message)
}

func main() {
	server.StartServer(New, "0.1", 1)
}
