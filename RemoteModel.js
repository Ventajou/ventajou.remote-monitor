// Pure logic for the remote-monitor plugin: the remote probe scripts, output
// parsing, SSH target validation, failure classification, and the history
// buckets. No QML and no Qt dependencies, so it stays unit-testable under node.

var METRIC_KEYS = ["cpu", "mem", "disk", "temp"]
var METRIC_LABELS = { cpu: "CPU", mem: "Memory", disk: "Disk", temp: "Temperature" }
// One colour per metric, used identically for the bar fill, the panel bar,
// the graph line and the icon tint.
var METRIC_COLORS = { cpu: "#7AA2F7", mem: "#9ECE6A", disk: "#E0AF68", temp: "#F7768E" }
// md-chip / md-memory / md-harddisk / md-thermometer, md-refresh, md-plus,
// md-close, md-drag, md-server, md-alert.
var ICON_CPU = String.fromCodePoint(0xF061A)
var ICON_MEM = String.fromCodePoint(0xF035B)
var ICON_DISK = String.fromCodePoint(0xF02CA)
var ICON_TEMP = String.fromCodePoint(0xF050F)
var ICON_REFRESH = String.fromCodePoint(0xF0450)
var ICON_PLUS = String.fromCodePoint(0xF0415)
var ICON_CLOSE = String.fromCodePoint(0xF0156)
var ICON_DRAG = String.fromCodePoint(0xF01DB)
var ICON_SERVER = String.fromCodePoint(0xF048B)
var ICON_ALERT = String.fromCodePoint(0xF0026)
var METRIC_ICONS = { cpu: ICON_CPU, mem: ICON_MEM, disk: ICON_DISK, temp: ICON_TEMP }

var RANGE_1H = 3600000
var RANGE_24H = 24 * 3600000
var RANGE_7D = 7 * 24 * 3600000
var BUCKET_5MIN = 300000
var BUCKET_1H = 3600000
var RAW_CAP = 120 // 1 hour of 30 s samples
var BUCKETS_5MIN_CAP = 288 // 24 hours of 5-minute buckets
var BUCKETS_1H_CAP = 168 // 7 days of hourly buckets
var RANGES = ["1h", "4h", "24h", "1w"]

// ---------------------------------------------------------------------------
// Remote probe scripts. Each is a fixed constant per OS: no user data is ever
// interpolated into it, and it prints exactly one line:
//
//   cpu=23 mem=41 disk=58 temp=62        (temp=na when undetectable)
//
// One `ssh` invocation collects all four metrics.

function linuxScript() {
  var lines = [
    // CPU needs two /proc/stat samples; a single read is only the average
    // since boot. busy = user+nice+system, idle = $5.
    "busy1=$(awk '/^cpu /{print $2+$3+$4}' /proc/stat 2>/dev/null)",
    "idle1=$(awk '/^cpu /{print $5}' /proc/stat 2>/dev/null)",
    "sleep 0.5",
    "busy2=$(awk '/^cpu /{print $2+$3+$4}' /proc/stat 2>/dev/null)",
    "idle2=$(awk '/^cpu /{print $5}' /proc/stat 2>/dev/null)",
    "cpu=$(awk -v b1=\"$busy1\" -v i1=\"$idle1\" -v b2=\"$busy2\" -v i2=\"$idle2\" 'BEGIN{d=(b2-b1)+(i2-i1); printf \"%d\", (d>0 ? 100*(b2-b1)/d : 0)}')",
    "case \"$cpu\" in ''|*[!0-9]*) cpu=0;; esac",
    // Memory: what is not available is in use.
    "mem=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf \"%d\", (t>0 ? 100*(1-a/t) : 0)}' /proc/meminfo 2>/dev/null)",
    "case \"$mem\" in ''|*[!0-9]*) mem=0;; esac",
    // Disk: root filesystem, percentage plus used/total in bytes.
    "disk=$(df -P / 2>/dev/null | awk 'NR==2{gsub(/%/,\"\",$5); print $5+0}')",
    "case \"$disk\" in ''|*[!0-9]*) disk=0;; esac",
    "diskUsed=$(df -P -k / 2>/dev/null | awk 'NR==2{print $3+0}'); diskUsed=$((diskUsed * 1024))",
    "diskTotal=$(df -P -k / 2>/dev/null | awk 'NR==2{print $2+0}'); diskTotal=$((diskTotal * 1024))",
    // Temperature: sensors(1) first, then the kernel thermal/hwmon files.
    "temp=\"\"",
    "if command -v sensors >/dev/null 2>&1; then",
    "  temp=$(sensors 2>/dev/null | grep -oE '[+-]?[0-9]+(\\.[0-9]+)?°C' | head -n 1 | tr -d '°C+')",
    "fi",
    "if [ -z \"$temp\" ]; then",
    "  for f in /sys/class/thermal/thermal_zone*/temp /sys/class/hwmon/hwmon*/temp*_input; do",
    "    [ -r \"$f\" ] || continue",
    "    v=$(cat \"$f\" 2>/dev/null) || continue",
    "    case \"$v\" in ''|*[!0-9-]*) continue;; esac",
    "    if [ ${#v} -ge 4 ]; then temp=$((v / 1000)); else temp=$v; fi",
    "    break",
    "  done",
    "fi",
    "case \"$temp\" in ''|*[!0-9.-]*) temp=na;; *) temp=$(printf '%.0f' \"$temp\" 2>/dev/null); [ -z \"$temp\" ] && temp=na;; esac",
    "printf 'cpu=%s mem=%s disk=%s temp=%s diskUsed=%s diskTotal=%s\\n' \"$cpu\" \"$mem\" \"$disk\" \"$temp\" \"$diskUsed\" \"$diskTotal\""
  ]
  return lines.join("\n")
}

function macScript() {
  var lines = [
    // The second `top` sample is the live rate; the first is since boot.
    // $7 of a "CPU usage:" line is the idle percentage.
    "cpu=$(top -l 2 -s 1 -n 0 2>/dev/null | awk '/^CPU usage:/{idle=$7} END{gsub(/%/\"\",idle); printf \"%d\", (idle!=\"\" ? 100 - (idle+0) : 0)}')",
    "case \"$cpu\" in ''|*[!0-9]*) cpu=0;; esac",
    // Memory: free + inactive + speculative pages are not in use.
    "total=$(sysctl -n hw.memsize 2>/dev/null)",
    "pagesize=$(vm_stat 2>/dev/null | awk '/page size of/{print $(NF-1)}')",
    "freePages=$(vm_stat 2>/dev/null | awk '/Pages free:/{print $3} /Pages inactive:/{print $3} /Pages speculative:/{print $3}' | awk '{s+=$1} END{print s+0}')",
    "mem=$(awk -v t=\"$total\" -v f=\"$freePages\" -v ps=\"$pagesize\" 'BEGIN{printf \"%d\", (t>0 && ps>0 ? 100*(1-(f*ps)/t) : 0)}')",
    "case \"$mem\" in ''|*[!0-9]*) mem=0;; esac",
    // Disk: root filesystem, percentage plus used/total in bytes.
    "disk=$(df -k / 2>/dev/null | awk 'NR==2{gsub(/%/\"\",$5); print $5+0}')",
    "case \"$disk\" in ''|*[!0-9]*) disk=0;; esac",
    "diskUsed=$(df -k / 2>/dev/null | awk 'NR==2{print $3+0}'); diskUsed=$((diskUsed * 1024))",
    "diskTotal=$(df -k / 2>/dev/null | awk 'NR==2{print $2+0}'); diskTotal=$((diskTotal * 1024))",
    // macOS has no official temperature CLI; only osx-cpu-temp if installed.
    "temp=$(osx-cpu-temp 2>/dev/null)",
    "case \"$temp\" in ''|*[!0-9.-]*) temp=na;; *) temp=$(printf '%.0f' \"$temp\" 2>/dev/null); [ -z \"$temp\" ] && temp=na;; esac",
    "printf 'cpu=%s mem=%s disk=%s temp=%s diskUsed=%s diskTotal=%s\\n' \"$cpu\" \"$mem\" \"$disk\" \"$temp\" \"$diskUsed\" \"$diskTotal\""
  ]
  return lines.join("\n")
}

function sshCommand(target, os) {
  return ["ssh",
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=5",
    "-o", "ServerAliveInterval=5",
    "-o", "ServerAliveCountMax=1",
    "-o", "LogLevel=ERROR",
    String(target), os === "mac" ? macScript() : linuxScript()]
}

// ---------------------------------------------------------------------------
// Parsing. Returns {cpu, mem, disk, temp} with temp null when the remote has
// no temperature source, or null when the output cannot be trusted.

function parseOutput(text) {
  if (typeof text !== "string" || text.length === 0 || text.length > 4096) return null
  var lines = text.split("\n")
  var line = ""
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].indexOf("cpu=") === 0) { line = lines[i]; break }
  }
  if (line === "") return null
  var values = {}
  var tokens = line.split(/\s+/)
  for (var j = 0; j < tokens.length; j++) {
    var eq = tokens[j].indexOf("=")
    if (eq > 0) values[tokens[j].slice(0, eq)] = tokens[j].slice(eq + 1)
  }
  function percent(key) {
    if (typeof values[key] !== "string" || !/^[0-9]+$/.test(values[key])) return null
    var n = parseInt(values[key], 10)
    return (n >= 0 && n <= 100) ? n : null
  }
  var cpu = percent("cpu"), mem = percent("mem"), disk = percent("disk")
  if (cpu === null || mem === null || disk === null) return null
  var temp = null
  if (values.temp === "na") temp = null
  else if (typeof values.temp === "string" && /^[0-9]+$/.test(values.temp)) {
    var t = parseInt(values.temp, 10)
    if (t >= 0 && t <= 120) temp = t
  }
  // Optional capacity figures, in bytes. Kept only when both are sane;
  // older scripts (or a remote that cannot report them) simply omit them.
  var diskUsed = null, diskTotal = null
  if (/^[0-9]+$/.test(values.diskUsed || "") && /^[0-9]+$/.test(values.diskTotal || "")) {
    var used = parseInt(values.diskUsed, 10), total = parseInt(values.diskTotal, 10)
    if (total > 0 && used >= 0 && used <= total) { diskUsed = used; diskTotal = total }
  }
  return { cpu: cpu, mem: mem, disk: disk, temp: temp, diskUsed: diskUsed, diskTotal: diskTotal }
}

// Human capacity: 230GB, 1TB, 512MB, 4.2GB. Whole numbers at >= 10 units,
// one decimal below that, trailing ".0" trimmed.
function formatBytes(bytes) {
  var n = Number(bytes)
  if (!isFinite(n) || n < 0) return "?"
  var units = ["B", "KB", "MB", "GB", "TB", "PB"]
  var i = 0
  while (i < units.length - 1 && n >= 1024) { n /= 1024; i++ }
  var text = n >= 10 ? String(Math.round(n)) : (Math.round(n * 10) / 10).toFixed(1).replace(/\.0$/, "")
  return text + units[i]
}

// ---------------------------------------------------------------------------
// Validation. A target is a single token: user@host or an ~/.ssh/config alias.
// Never interpolated into a shell string, and never allowed to start with "-"
// (which ssh would read as an option).

function validateTarget(raw) {
  var value = String(raw || "").replace(/^\s+|\s+$/g, "")
  if (value === "") return { ok: false, error: "emptySsh" }
  if (value.length > 255) return { ok: false, error: "invalidSsh" }
  if (value.charAt(0) === "-") return { ok: false, error: "invalidSsh" }
  if (!/^[A-Za-z0-9][A-Za-z0-9._%+@:-]*$/.test(value)) return { ok: false, error: "invalidSsh" }
  if (value.indexOf("..") >= 0) return { ok: false, error: "invalidSsh" }
  var at = value.indexOf("@")
  if (at >= 0 && (at === 0 || at === value.length - 1 || value.indexOf("@", at + 1) >= 0))
    return { ok: false, error: "invalidSsh" }
  return { ok: true, value: value }
}

function validateName(raw) {
  var value = String(raw || "").replace(/^\s+|\s+$/g, "")
  if (value === "") return { ok: false, error: "emptyName" }
  if (value.length > 64 || /[\r\n]/.test(value)) return { ok: false, error: "invalidName" }
  return { ok: true, value: value }
}

function describeError(code, stderr, parsed) {
  if (code === 0 && parsed === null) return "badOutput"
  var text = String(stderr || "")
  if (/Connection timed out|timed out|Operation timed out/i.test(text)) return "timeout"
  if (/Permission denied/i.test(text)) return "auth"
  if (/Host key verification failed|REMOTE HOST IDENTIFICATION/i.test(text)) return "hostkey"
  if (/Name or service not known|Could not resolve hostname|Temporary failure in name resolution|nodename nor servname/i.test(text)) return "dns"
  if (/Connection refused/i.test(text)) return "refused"
  if (/Connection reset|No route to host|Network is unreachable|Connection lost/i.test(text)) return "unreachable"
  return "unknown"
}

function makeId() {
  return Date.now().toString(36) + Math.random().toString(36).slice(2, 8)
}

function sanitizeForTooltip(value) {
  return String(value || "").replace(/[<>&]/g, "")
}

function clampPercent(value) {
  var n = Number(value)
  if (!isFinite(n)) return 0
  return Math.max(0, Math.min(100, n))
}

// ---------------------------------------------------------------------------
// History. Raw samples live in memory for 1 h; persisted aggregates are
// 5-minute buckets for 24 h and hourly buckets for 7 days, so a week of
// history costs a few hundred numbers per metric instead of ~20,000.

function bucketStart(t, sizeMs) {
  return Math.floor(t / sizeMs) * sizeMs
}

function emptyBucket(t) {
  return { t: t, cpu: [0, 0], mem: [0, 0], disk: [0, 0], temp: [0, 0] }
}

// Returns a new array with the sample folded into its bucket, pruned to cap.
function addToBucket(buckets, t, values, sizeMs, cap, maxAgeMs) {
  var next = Array.isArray(buckets) ? buckets.slice() : []
  var start = bucketStart(t, sizeMs)
  var bucket = next.length > 0 && next[next.length - 1].t === start ? next[next.length - 1] : null
  if (!bucket) {
    bucket = emptyBucket(start)
    next.push(bucket)
  }
  for (var i = 0; i < METRIC_KEYS.length; i++) {
    var key = METRIC_KEYS[i]
    var v = values ? values[key] : null
    if (v !== null && v !== undefined && isFinite(Number(v))) {
      bucket[key][0] += Number(v)
      bucket[key][1] += 1
    }
  }
  var cutoff = t - maxAgeMs
  while (next.length > 0 && next[0].t < cutoff) next.shift()
  while (next.length > cap) next.shift()
  return next
}

function pruneBuckets(buckets, maxAgeMs, now) {
  if (!Array.isArray(buckets)) return []
  var cutoff = now - maxAgeMs
  return buckets.filter(function (b) { return b && typeof b.t === "number" && b.t >= cutoff })
}

function bucketValue(bucket, key) {
  var cell = bucket ? bucket[key] : null
  if (!cell || typeof cell[1] !== "number" || cell[1] <= 0) return null
  return Math.round(cell[0] / cell[1] * 10) / 10
}

function seriesFromBuckets(buckets, fromMs) {
  var points = []
  for (var i = 0; i < buckets.length; i++) {
    if (buckets[i].t < fromMs) continue
    points.push({ t: buckets[i].t, cpu: bucketValue(buckets[i], "cpu"),
      mem: bucketValue(buckets[i], "mem"), disk: bucketValue(buckets[i], "disk"),
      temp: bucketValue(buckets[i], "temp") })
  }
  return points
}

// Points for a range: {t, cpu, mem, disk, temp} with null for a missing metric.
function seriesForRange(raw, buckets5, buckets1h, range, now) {
  if (range === "1h") {
    var fresh = (raw || []).filter(function (p) { return p.t >= now - RANGE_1H })
    if (fresh.length >= 6) return fresh
    return seriesFromBuckets(pruneBuckets(buckets5, RANGE_24H, now), now - RANGE_1H)
  }
  if (range === "4h") return seriesFromBuckets(pruneBuckets(buckets5, RANGE_24H, now), now - 4 * 3600000)
  if (range === "24h") return seriesFromBuckets(pruneBuckets(buckets5, RANGE_24H, now), now - RANGE_24H)
  return seriesFromBuckets(pruneBuckets(buckets1h, RANGE_7D, now), now - RANGE_7D)
}

// Validate persisted history before trusting any of it: caps sizes, drops
// malformed buckets, and prunes anything older than a week.
function validateHistoryData(data, now) {
  var result = { buckets5: {}, buckets1h: {} }
  if (!data || typeof data !== "object") return result
  function clean(source, cap, maxAgeMs) {
    var out = []
    if (!source || typeof source !== "object") return out
    for (var id in source) {
      var arr = source[id]
      if (!Array.isArray(arr)) continue
      var cleaned = []
      for (var i = 0; i < arr.length && cleaned.length < cap; i++) {
        var b = arr[i]
        if (!b || typeof b.t !== "number" || b.t < now - maxAgeMs || b.t > now + 60000) continue
        var nb = emptyBucket(Math.round(b.t))
        var ok = true
        for (var k = 0; k < METRIC_KEYS.length; k++) {
          var cell = b[METRIC_KEYS[k]]
          if (cell && typeof cell[0] === "number" && typeof cell[1] === "number" && cell[0] >= 0 && cell[1] >= 0 && cell[1] <= 10000) {
            nb[METRIC_KEYS[k]] = [cell[0], cell[1]]
          }
        }
        cleaned.push(nb)
      }
      if (cleaned.length > 0) out.push([id, cleaned])
    }
    return out
  }
  var five = clean(data.buckets5, BUCKETS_5MIN_CAP, RANGE_24H)
  for (var a = 0; a < five.length; a++) result.buckets5[five[a][0]] = five[a][1]
  var hourly = clean(data.buckets1h, BUCKETS_1H_CAP, RANGE_7D)
  for (var b = 0; b < hourly.length; b++) result.buckets1h[hourly[b][0]] = hourly[b][1]
  return result
}
