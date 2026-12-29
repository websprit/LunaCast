///|
/// Linux `--dispatch=ebpf` zero-hop `SO_ATTACH_REUSEPORT_EBPF` multi-process launcher:
/// - Binds all `N` workers directly to the external UDP port with `SO_REUSEPORT` (`reuse_port_lb=true`)
/// - Loads `BPF_PROG_TYPE_SK_REUSEPORT` & `BPF_MAP_TYPE_REUSEPORT_SOCKARRAY` directly via `bpf()` syscall
/// - Receives each worker's UDP socket `fd` over an authenticated abstract Unix socket (`SCM_RIGHTS`)
/// - Bypasses `PureCidRouter` and proxy HMAC envelopes completely on both RX and TX paths!

///|
async fn WorkerSupervisor::run_ebpf(
  self : WorkerSupervisor,
  cid_secret : @cid.CidSecret,
  on_ready : (@socket.Addr, Array[Int32]) -> Unit,
  should_stop : () -> Bool,
) -> Bool {
  let cfg = self.cfg
  let num_w = cfg.workers
  let rand_tok = encode_hex_bytes(@driver.crypto_rand(12)[:])
  let ebpf_sock_name = "lunacast-ebpf-\{cfg.node_id}-\{rand_tok}"
  match
    @driver.EbpfSteering::try_create(
      node_id=cfg.node_id,
      worker_count=num_w,
      secret=cid_secret,
      sock_name=ebpf_sock_name,
      auth_token=self.local_l2_key,
    ) {
    Ok(steering) => {
      println(
        "[LunaCast] Linux kernel SO_ATTACH_REUSEPORT_EBPF active (node=\{cfg.node_id}, workers=\{num_w})",
      )
      defer steering.close()
      @async.with_task_group(group => {
        defer steering.set_draining(true)
        self.serve(
          group,
          ReusePort(steering, ebpf_sock_name),
          on_ready,
          should_stop,
        )
      })
      return true
    }
    Err(reason) =>
      if !cfg.ebpf_fallback_pure {
        raise Failure::Failure(
          "--dispatch=ebpf requires Linux kernel SO_ATTACH_REUSEPORT_EBPF (\{reason}); pass --ebpf-fallback=true to use pure dispatcher",
        )
      } else {
        println(
          "[LunaCast] --dispatch=ebpf unavailable (\{reason}); falling back to --dispatch=pure",
        )
      }
  }
  false
}
