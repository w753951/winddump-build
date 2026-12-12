# WindDump

万得 App（com.wind.info.iphone）进程内接口探针。

- hook `SpeedRequestManage` / `SQSkyClient` 的请求下发点
- 落盘请求对象、protobuf 原始字节、关键类方法表
- 支持通过命令文件改字段后原地重发（复用已登录的 Sky 长连接）

输出目录：`/var/mobile/Documents/WindDump/`

编译产物见 Actions artifacts：`WindDump.dylib`
