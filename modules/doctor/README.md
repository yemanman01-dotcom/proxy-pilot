# doctor（未实现）
规划：只读检查 OS、SSH、防火墙、Docker/Compose 版本、镜像 digest、端口绑定、IPAM（含 ip_range）、端点和容器状态、Web/代理 TLS、证书文件与续期 timer、反代认证、订阅及实际流量验收状态。输出 PASS/WARN/FAIL/UNKNOWN 与明确建议；不自动修改；日志脱敏，不获取/展示订阅凭据、Token、私钥。未配置代理时报告待验收，不伪报成功。
