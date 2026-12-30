package main

import (
 "bytes"
 "context"
 "encoding/json"
 "flag"
 "fmt"
 "io"
 "net"
 "net/http"
 "net/url"
 "strconv"
 "os"
 "runtime"
 "sort"
 "sync"
 "sync/atomic"
 "syscall"
 "time"
)

func cpu() float64 {
 var r syscall.Rusage
 if err:=syscall.Getrusage(syscall.RUSAGE_SELF,&r);err!=nil{panic(err)}
 return float64(r.Utime.Sec+r.Stime.Sec)+float64(r.Utime.Usec+r.Stime.Usec)/1e6
}
func main() {
 target:=flag.String("url","","loopback URL")
 expectedPath:=flag.String("expected","","expected body file")
 overloadPath:=flag.String("expected-overload","","expected body file for an allowed HTTP 503")
 contentType:=flag.String("content-type","","required response Content-Type")
 clients:=flag.Int("clients",1,"concurrent requests")
 duration:=flag.Duration("duration",3*time.Second,"measurement duration")
 requestCount:=flag.Int64("requests",0,"fixed request count; zero uses duration")
 localPortStart:=flag.Int("local-port-start",0,"first explicitly bound reusable loopback source port; zero uses OS allocation")
 keepAlive:=flag.Bool("keep-alive",false,"reuse HTTP/1.1 connections")
 flag.Parse()
 if *clients<1||*clients>64||*duration<100*time.Millisecond||*requestCount<0{panic("invalid parameters")}
 parsed,err:=url.Parse(*target)
 if err!=nil||parsed.Scheme!="http"||parsed.Hostname()!="127.0.0.1"||parsed.User!=nil||parsed.Fragment!=""{panic("expected literal HTTP loopback")}
 port,err:=strconv.Atoi(parsed.Port())
 if err!=nil||port<1||port>65535{panic("expected explicit loopback port")}
 expected,err:=os.ReadFile(*expectedPath);if err!=nil{panic(err)}
 var overloadBody []byte
 if *overloadPath!="" {
  overloadBody,err=os.ReadFile(*overloadPath);if err!=nil{panic(err)}
 }
 var dialCount atomic.Int64
 dial:=func(ctx context.Context,network,address string)(net.Conn,error){
  d:=net.Dialer{Timeout:3*time.Second}
  number:=dialCount.Add(1)
  if *localPortStart>0 {
   port:=*localPortStart+int(number)-1
   if port>65535{return nil,fmt.Errorf("source port budget exhausted")}
   d.LocalAddr=&net.TCPAddr{IP:net.ParseIP("127.0.0.1"),Port:port}
   d.Control=func(_, _ string,c syscall.RawConn)error{
    var optionErr error
    err:=c.Control(func(fd uintptr){optionErr=syscall.SetsockoptInt(int(fd),syscall.SOL_SOCKET,syscall.SO_REUSEADDR,1)})
    if err!=nil{return err};return optionErr
   }
  }
  return d.DialContext(ctx,network,address)
 }
 transport:=&http.Transport{
  Proxy:nil,DisableKeepAlives:!*keepAlive,DisableCompression:true,ForceAttemptHTTP2:false,
  MaxConnsPerHost:*clients,MaxIdleConns:*clients,MaxIdleConnsPerHost:*clients,
  DialContext:dial,
 }
 defer transport.CloseIdleConnections()
 client:=&http.Client{Transport:transport,Timeout:5*time.Second,
  CheckRedirect:func(_ *http.Request,_ []*http.Request)error{return http.ErrUseLastResponse},
 }
 var failures atomic.Int64
 var attempts atomic.Int64
 var submitted,completed,overloaded atomic.Int64
 var errorMu sync.Mutex
 var firstError string
 recordError:=func(s string){failures.Add(1);errorMu.Lock();if firstError==""{firstError=s};errorMu.Unlock()}
 samples:=make([][]int64,*clients)
 startGate:=make(chan struct{})
 var wg sync.WaitGroup
 var started,deadline time.Time
 for worker:=0;worker<*clients;worker++{
  wg.Add(1)
  go func(worker int){
   defer wg.Done()
   local:=make([]int64,0,10000)
   <-startGate
   for *requestCount>0 || time.Now().Before(deadline) {
    if *requestCount>0 && attempts.Add(1)>*requestCount {break}
    req,err:=http.NewRequest("GET",*target,nil);if err!=nil{recordError(err.Error());break}
    req.Close=!*keepAlive;req.Header.Set("Accept","*/*");req.Header.Set("User-Agent","matched-framework-benchmark/1")
    start:=time.Now()
    submitted.Add(1)
    res,err:=client.Do(req)
    if err!=nil{recordError(err.Error());continue}
    body,readErr:=io.ReadAll(io.LimitReader(res.Body,65537));res.Body.Close()
    elapsed:=time.Since(start).Nanoseconds()
    if readErr==nil && len(body)<=65536 {completed.Add(1)}
    mediaTypeOK:=*contentType==""||res.Header.Get("Content-Type")==*contentType
    if readErr==nil&&mediaTypeOK&&res.StatusCode==503&&*overloadPath!=""&&bytes.Equal(body,overloadBody) {
     overloaded.Add(1)
     continue
    }
    if readErr!=nil||!mediaTypeOK||res.StatusCode!=200||!bytes.Equal(body,expected){
     recordError(fmt.Sprintf("response mismatch: status=%d bytes=%d read_error=%v",res.StatusCode,len(body),readErr));continue
    }
    local=append(local,elapsed)
   }
   samples[worker]=local
  }(worker)
 }
 beforeCPU:=cpu()
 started=time.Now();deadline=started.Add(*duration);close(startGate)
 wg.Wait()
 wall:=time.Since(started).Seconds();usedCPU:=cpu()-beforeCPU
 var all []int64
 for _,s:=range samples{all=append(all,s...)}
 sort.Slice(all,func(i,j int)bool{return all[i]<all[j]})
 percentile:=func(p float64)float64{if len(all)==0{return 0};i:=int(float64(len(all))*p+.999999)-1;if i<0{i=0};return float64(all[i])/1e6}
 result:=map[string]any{
  "requests":len(all),"errors":failures.Load(),"first_error":firstError,
  "submitted":submitted.Load(),"completed_http":completed.Load(),"overloaded":overloaded.Load(),
  "attempted_per_second":float64(submitted.Load())/wall,
  "completed_per_second":float64(completed.Load())/wall,
  "overloaded_per_second":float64(overloaded.Load())/wall,
  "clients":*clients,"wall_seconds":wall,"requests_per_second":float64(len(all))/wall,
  "requested_count":*requestCount,
  "local_port_start":*localPortStart,
  "keep_alive":*keepAlive,"connections":dialCount.Load(),
  "p50_ms":percentile(.5),"p95_ms":percentile(.95),"p99_ms":percentile(.99),
  "client_cpu_seconds":usedCPU,"client_gomaxprocs":runtime.GOMAXPROCS(0),"go_version":runtime.Version(),
 }
 if err:=json.NewEncoder(os.Stdout).Encode(result);err!=nil{panic(err)}
 if failures.Load()>0||len(all)==0&&overloaded.Load()==0{os.Exit(2)}
}
