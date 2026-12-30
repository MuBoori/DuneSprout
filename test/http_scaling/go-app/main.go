package main

import (
 "context"
 "fmt"
 "io"
 "log/slog"
 "net"
 "net/http"
 "os"
 "os/signal"
 "strconv"
 "strings"
 "syscall"
 "time"

 laravel "go.laravel.com"
 "go.laravel.com/config"
 "go.laravel.com/crypt"
 "go.laravel.com/routing"
 "go.laravel.com/web"
)

type Attributes struct {
 Name string `json:"name"`
 Active bool `json:"active"`
 Value int `json:"value"`
}
type Item struct {
 Type string `json:"type"`
 ID string `json:"id"`
 Attributes Attributes `json:"attributes"`
}
type Document struct { Data []Item `json:"data"` }
type connectionKey struct{}

func canonicalID(s string) bool {
 if len(s) == 0 || len(s) > 19 || s[0] < '1' || s[0] > '9' { return false }
 for _, c := range s { if c < '0' || c > '9' { return false } }
 n, err := strconv.ParseInt(s,10,64)
 return err == nil && n > 0
}

func main() {
 if len(os.Args) != 2 { panic("expected static route count") }
 count, err := strconv.Atoi(os.Args[1]); if err != nil || count < 1 || count > 64 { panic("route count") }
 records := make([]Item,16)
 for i := range records {
  records[i] = Item{Type:"items",ID:strconv.Itoa(i+1),Attributes:Attributes{Name:fmt.Sprintf("item %d",i+1),Active:true,Value:i+1}}
 }
 env := config.NewEnv(map[string]string{
  "APP_ENV":"production", "APP_DEBUG":"false", "APP_URL":"http://127.0.0.1",
  "APP_KEY":crypt.GenerateKey(crypt.AES256GCM), "APP_CIPHER":"AES-256-GCM",
  "CACHE_STORE":"memory", "SESSION_DRIVER":"memory",
  "FEATURE_STORE":"memory", "WORKFLOW_STORE":"memory",
  "QUEUE_CONNECTION":"sync", "BROADCAST_CONNECTION":"discard",
  "OTEL_SDK_DISABLED":"true",
 })
 app, err := laravel.New(laravel.Options{
  Env:env,
  Logger:slog.New(slog.NewTextHandler(io.Discard,&slog.HandlerOptions{Level:slog.LevelError})),
  Routes:laravel.Routes{API:func(r *routing.Router,_ *config.Config) {
   for i:=0;i<count;i++ {
    r.Get(fmt.Sprintf("/text/%d",i),func(*web.Request)*web.Response { return web.Text(strings.Repeat("x",128)) }).Name(fmt.Sprintf("text.%d",i))
   }
   r.Get("/items/{id}",func(r *web.Request)*web.Response {
    n,_:=strconv.ParseInt(r.PathValue("id"),10,64)
    return web.Text("item:"+strconv.FormatInt(n,10))
   }).Where("id",canonicalID).Name("items.show")
   r.Get("/json",func(*web.Request)*web.Response {
    return web.JSON(Document{Data:records}).WithHeader("Content-Type","application/vnd.api+json")
   }).Name("items.json")
  }},
 })
 if err != nil { panic(err) }; defer app.Close()
 ln,err:=net.Listen("tcp4","127.0.0.1:0");if err!=nil {panic(err)}
 reuse:=os.Getenv("BENCH_KEEP_ALIVE")=="true"
 handler:=http.HandlerFunc(func(w http.ResponseWriter,r *http.Request){
  count:=r.Context().Value(connectionKey{}).(*int)
  *count++
  if !reuse || *count>=16 { w.Header().Set("Connection","close") }
  app.ServeHTTP(w,r)
 })
 server:=&http.Server{Handler:handler,ReadHeaderTimeout:15*time.Second,ReadTimeout:15*time.Second,WriteTimeout:15*time.Second,IdleTimeout:2*time.Second,MaxHeaderBytes:16384,
  ConnContext:func(ctx context.Context,_ net.Conn)context.Context{return context.WithValue(ctx,connectionKey{},new(int))}}
 server.SetKeepAlivesEnabled(reuse)
 stop:=make(chan os.Signal,1);signal.Notify(stop,syscall.SIGTERM,syscall.SIGINT)
 go func(){<-stop;ctx,cancel:=context.WithTimeout(context.Background(),2*time.Second);defer cancel();_ = server.Shutdown(ctx)}()
 fmt.Printf("READY %d\n",ln.Addr().(*net.TCPAddr).Port)
 if err:=server.Serve(ln);err!=nil && err!=http.ErrServerClosed {panic(err)}
}
