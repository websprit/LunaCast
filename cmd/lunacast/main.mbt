///|
/// Unified single-binary entrypoint for LunaCast (`--role=standalone|worker|router`).
/// Supports:
/// - Single-core zero-hop mode (`--role=standalone --workers=1`)
/// - Multi-core pure-MoonBit mode (`--role=standalone --workers=N --dispatch=pure`)
/// - Dedicated worker/router roles (`--role=worker`, `--role=router --worker-addrs=...`)
/// - Raw QUIC (`ALPN="moqt-23"`) + Browser WebTransport over HTTP/3 (`ALPN="h3"`)
/// - L2 32B Loopback TCP intra-node cascade + L3 Raw QUIC mTLS inter-node cascade
/// - Graceful `SIGTERM` / authenticated `POST /drain` -> MOQT `GOAWAY(new_session_uri)` migration

///|
fn format_pids(pids : ArrayView[Int32]) -> String {
  let sb = StringBuilder(capacity=pids.length() * 8)
  for i = 0; i < pids.length(); i = i + 1 {
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_string(pids[i].to_string())
  }
  sb.to_string()
}

///|
async fn main {
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM, SIGBREAK])
  let status = run_lunacast(@env.args(), println, line => {
    @stdio.stdout.write(line + "\n")
  })
  if status != 0 {
    @env.exit(status)
  }
}

///|
async fn run_lunacast(
  raw_args : Array[String],
  emit : (String) -> Unit,
  send_ready : async (String) -> Unit,
) -> Int32 {
  let exe_path = if raw_args.length() > 0 { raw_args[0] } else { "lunacast" }
  if raw_args.length() >= 2 && raw_args[1] == "token" {
    match @server.run_token_subcommand(raw_args[2:]) {
      Ok(out) => {
        emit(out)
        return 0
      }
      Err(msg) => {
        emit(
          "[LunaCast] token error: \{msg}\nRun 'lunacast token --help' for usage.",
        )
        return 1
      }
    }
  }
  for i = 1; i < raw_args.length(); i = i + 1 {
    let a = raw_args[i]
    if a == "--help" || a == "-h" {
      emit(@server.cli_usage_text())
      return 0
    }
    if a == "--version" || a == "-V" {
      emit(@server.version_string)
      return 0
    }
  }

  match @server.parse_cli_args(raw_args[:]) {
    Err(msg) => {
      emit("[LunaCast] CLI error: \{msg}\nUse --help for usage information.")
      return 1
    }
    Ok(parsed_cfg) => {
      let cfg = match parsed_cfg.resolve_secret_files() {
        Ok(c) => c
        Err(msg) => {
          emit("[LunaCast] Secret file error: \{msg}")
          return 1
        }
      }
      match cfg.validate_runtime_security() {
        Ok(_) => ()
        Err(msg) => {
          emit("[LunaCast] Security policy error: \{msg}")
          return 1
        }
      }
      if cfg.role() is Router && cfg.worker_addrs().is_empty() {
        emit(
          "[LunaCast] CLI error: --role=router requires --worker-addrs=<ip:port,...>",
        )
        return 1
      }
      @async.with_task_group(group => {
        // Startup is also consumed over pipes. Avoid depending on libc's
        // line buffering when the optional native socket code is absent.
        let ready = fn(line : String) {
          group.spawn_bg(allow_failure=true, () => send_ready(line))
        }
        match cfg.role() {
          Standalone =>
            if cfg.workers() <= 1 {
              let worker = @server.WorkerRuntime::new(cfg)
              worker.run(on_ready=info => {
                let mesh_s = match info.mesh_addr {
                  Some(a) => a.to_string()
                  None => "off"
                }
                let admin_s = match info.admin_addr {
                  Some(a) => a.to_string()
                  None => "off"
                }
                ready(
                  "LUNACAST_READY mode=single node=\{info.node_id} listen=\{info.quic_addr} loop=\{info.loop_addr} mesh=\{mesh_s} admin=\{admin_s} quic_engine=\{cfg.quic_engine().name()} quic_cc=\{cfg.quic_cc_name()} cert_sha256=\{info.cert_sha256_hex}",
                )
              })
            } else {
              let cert = @server.derive_public_cert(cfg)
              let sha_hex = cert.sha256_hex()
              @server.run_multiprocess_cluster(exe_path, cfg, on_cluster_ready=(
                pub_addr,
                pids,
              ) => {
                ready(
                  "LUNACAST_READY mode=multiprocess node=\{cfg.node_id()} workers=\{cfg.workers()} listen=\{pub_addr} worker_pids=\{format_pids(pids[:])} quic_engine=\{cfg.quic_engine().name()} quic_cc=\{cfg.quic_cc_name()} cert_sha256=\{sha_hex}",
                )
              })
            }
          Worker => {
            let worker = @server.WorkerRuntime::new(cfg)
            worker.run(on_ready=info => {
              let mesh_s = match info.mesh_addr {
                Some(a) => a.to_string()
                None => "off"
              }
              let admin_s = match info.admin_addr {
                Some(a) => a.to_string()
                None => "off"
              }
              ready(
                "LUNACAST_WORKER_READY node=\{info.node_id} slot=\{info.worker_slot} quic=\{info.quic_addr} loop=\{info.loop_addr} mesh=\{mesh_s} admin=\{admin_s} quic_engine=\{cfg.quic_engine().name()} quic_cc=\{cfg.quic_cc_name()}",
              )
            })
          }
          Router =>
            @server.run_standalone_router(cfg, on_ready=(pub_a, ret_a, n_w) => {
              ready(
                "LUNACAST_ROUTER_READY node=\{cfg.node_id()} listen=\{pub_a} return=\{ret_a} workers=\{n_w}",
              )
            })
        }
      })
      0
    }
  }
}
