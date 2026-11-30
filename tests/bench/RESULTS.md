# Loopback load test, 2026-11-30

All three client gateway workers kept their original PID, served a checked request after each load stage, and exited with status 0. HTTP/1.1 and HTTP/2 completed every measured request successfully. HTTP/3 returned transport errors during connection rotation and had the highest mixed-load tail latency.

## Workload

The client was commit `7bc9e1f` on x86-64 Linux 7.3.5, AMD Ryzen 9 7945HX, OpenResty 1.31.9.1, libcurl 8.23.0, OpenSSL 4.1.0, ngtcp2 1.26.0, and nghttp3 1.19.0. Four `wrk` threads, one gateway worker, and one TLS origin worker shared the host. Each protocol ran separately. The gateway checked the origin's negotiated HTTP version, request ID, status and response bytes.

```sh
python3 tests/bench/run.py "$TEST_NGINX_LOAD_MODULES" --nginx "$TEST_NGINX_BINARY" --log-dir /tmp/bench-logs
```

The steady stage used 64 connections and 1 KiB GET responses for 30 seconds. The mixed stage used 128 connections for 60 seconds. Of every 20 mixed requests, one triggered a 10 ms upstream timeout, one cancelled a Lua light thread, one disabled connection reuse, and one echoed a 64 KiB binary POST. The timeout and cancellation cases then issued a GET. The origin rotated connections after 1,000 requests. The table excludes the 3-second warmups.

| Origin protocol | Load | Completed responses | HTTP errors | Successful req/s | End-to-end p99 | Gateway peak RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| HTTP/1.1 | Steady | 916,287 | 0 | 30,513 | 3.9 ms | 32.0 MiB |
| HTTP/2 | Steady | 966,841 | 0 | 32,199 | 17.8 ms | 35.2 MiB |
| HTTP/3 | Steady | 1,015,829 | 1,359 | 33,792 | 13.9 ms | 33.7 MiB |
| HTTP/1.1 | Mixed | 482,256 | 0 | 8,031 | 47.4 ms | 42.2 MiB |
| HTTP/2 | Mixed | 1,449,140 | 0 | 24,132 | 18.1 ms | 49.3 MiB |
| HTTP/3 | Mixed | 1,285,561 | 4,913 | 21,332 | 241.7 ms | 41.6 MiB |

The six stages produced 6,115,914 completed responses. `wrk` also reported one downstream timeout during the HTTP/3 mixed stage. HTTP error counts exclude deliberately triggered upstream timeouts. The mixed stages exercised 24,119, 72,463, and 64,284 deliberate timeouts respectively, with the same number of cancellations. One second after mixed load, gateway RSS was 42.2, 45.5, and 41.3 MiB respectively. Longer runs are needed to assess memory growth over time.

## HTTP/3 connection rotation

At the default limit, 0.134% of completed steady responses and 0.382% of mixed responses were HTTP errors. A diagnostic build captured libcurl's error buffer reporting `ngtcp2_conn_writev_stream returned error: ERR_DRAINING`. A separate HTTP/3 run on the CI combination of OpenResty 1.27.1.2 and Debian libcurl 8.14.1 also recorded send errors. Its gateway exited with status 0.

Two checks isolated the influence of the origin's connection limit.

- Stock `curl --parallel --parallel-max 64 --http3-only` sent 50,000 GETs directly to the TLS origin. At a limit of 1,000, ten transfers returned curl error 55. At 1,000,000, all 50,000 succeeded.
- Through the gateway at a limit of 1,000,000, all 305,029 steady responses and 428,937 mixed responses succeeded. The 128-connection mixed run included 21,453 cancellations and 21,453 intentional timeouts. This run lasted 10 seconds steady and 20 seconds mixed.

```sh
python3 tests/bench/run.py "$TEST_NGINX_LOAD_MODULES" --nginx "$TEST_NGINX_BINARY" \
  --protocol 3 --duration 10 --stress-duration 20 --origin-keepalive-requests 1000000
```

## Native memory checks and shutdown

The native module was rebuilt with GCC AddressSanitizer and UndefinedBehaviorSanitizer. Across all three protocols and an additional HTTP/3 run at the default rotation limit, the instrumented gateway processed 1,206,610 completed responses including warmups. Every gateway exited with status 0. Neither sanitizer reported a fault. Leak detection was disabled. OpenResty and libcurl used their regular builds.

The first HTTP/3 runs used a 15-second shutdown deadline. After mixed traffic, the harness reached this deadline and sent SIGKILL to the separate QUIC origin. On a repeat with a longer deadline, the gateway exited cleanly in 0.03 seconds and the origin exited cleanly in 73.73 seconds. The runner now allows 90 seconds for shutdown and reports any forced stop separately.
