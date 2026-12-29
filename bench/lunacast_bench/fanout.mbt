///|
/// The supervisor owns the subprocesses. Each receiver runs a complete
/// event loop with independent QUIC, SFrame and replay state per subscriber.
/// A single address exercises one relay. With L2, slot 0 owns the track
/// and the following slots serve disjoint sets of subscribers.
async fn run_fanout(
  args : Array[String],
  stderr~ : &@process.ProcessOutput = @stdio.stderr,
) -> Unit {
  guard args[:] is [exe, _, targets, cert, dir, shards, subs, mbps, sf, frames] else {
    fail(
      "netem-fanout <addr[,addr...]> <cert_seed> <new_dir> <shards> <subs> <mbps> <sframe:0|1> <frames>",
    )
  }
  let cfg = NetemShard::parse(["0", dir, shards, subs, mbps, sf, frames])
  let addrs = targets.split(",").map(s => s.to_owned()).to_array()
  guard (addrs.length() == 1 || addrs.length() == cfg.shards + 1) &&
    !addrs.any(s => s.is_empty()) else {
    fail("expected one shared endpoint or one endpoint per process")
  }
  let cc = @env.get_env_var("NETEM_CC").unwrap_or("newreno")
  let window = @env.get_env_var("NETEM_WINDOW").unwrap_or("auto")
  @fs.mkdir(dir, allow_exist=false)
  let reports = Array::make(cfg.shards + 1, "")
  let mut failed = None
  @async.with_timeout(130_000 + cfg.frames * 20, () => {
    @async.with_task_group(group => {
      for part in 0..<=cfg.shards {
        group.spawn_bg(() => {
          let target = if addrs.length() == 1 { addrs[0] } else { addrs[part] }
          let (code, stdout) = @process.collect_stdout(
            exe,
            [
              "netem-shard",
              target,
              cert,
              part.to_string(),
              dir,
              shards,
              subs,
              mbps,
              sf,
              frames,
            ],
            stderr~,
          )
          let report = stdout.text()
          @fs.write_file(
            "\{dir}/part-\{part}.csv",
            report,
            create_mode=CreateNew,
          )
          // Let other processes flush even incomplete receipts. Killing them
          // on the first error hides which subscriber or group fell behind.
          if code != 0 && failed is None {
            failed = Some((part, code))
            @fs.write_file(dir + "/abort", b"failed", create_mode=CreateNew)
          }
          reports[part] = report
        })
      }
    })
  })
  if failed is Some((part, code)) {
    let receipts = match failed_receipt_count(reports, cfg.subs, cfg.frames) {
      Some(n) => "\{n}/\{cfg.subs * cfg.frames} verified receipts"
      None => "receipt count unavailable"
    }
    fail("shard \{part} exited with code \{code}, \{receipts}")
  }
  let summary = summarize_shards(
    reports,
    cfg.subs,
    cfg.payload_size / 2500,
    cfg.frames,
    cfg.encrypted,
    cc,
    window,
  )
  if summary is Object(row) {
    row["publisher"] = @json.parse(
      @fs.read_file(dir + "/publisher.json").text(),
    )
  }
  @stdio.stdout.write(summary.stringify() + "\n")
}
