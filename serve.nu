# webstat: page views from folkets.dk and klimaleksikon.dk (the sites in
# config.nuon), as events in an xs store.
#
# Deployed by pushing to cross.stream, which reads the features from
# cross-stream.nuon. Locally:
#
#   http-nu :3080 --store ./store --services --datastar serve.nu
#
# POST /hit takes what a site's beacon reports, normally through the site's
# first-party collector nyt.php (adblockers leave a site's own requests
# alone, and PHP sees the reader's IP). The Origin header names the site.
# Four kinds, each its own topic under `webstat.<site>.`:
#
#   pageview  a page was opened (path, title, node, referrer, device ...)
#   read      the reader got through 50 or 100 percent of the article
#   leave     seconds the page was visible, sent when it is hidden
#   click     a click on a support or subscription link
#   search    what a reader searched for, and how many results it gave
#
# No IP address or user agent is stored: the visitor is a hash of IP, user
# agent and a salt that lives in memory for one day, so a visitor can be
# counted once a day and never followed across days.
#
# The service in services/stats.nu keeps the events in SQLite and makes
# today's figures and a history per day for each site from them; the service in services/alerts.nu pushes
# the morning report and articles taking off to the app. The page shows every site side by side
# (the overview), or one site with `?site=`, and is live: Datastar opens
# GET /updates, which sends the board as it stands and then a new board
# every time the stats service writes. public/ makes the page an installable app.

use http-nu/router *
use http-nu/datastar *
use ./lib.nu *
use ./attention.nu *
use ./push.nu

const HERE = (path self .)
const CONFIG = (path self ./config.nuon)

# The Datastar bundle: cross.stream says where in $DATASTAR_JS_PATH; local
# http-nu 0.18 serves it here.
const DATASTAR_JS = "/datastar@1.0.4.js"

def datastar-js []: nothing -> string {
  $env.DATASTAR_JS_PATH? | default $DATASTAR_JS
}

# The reader's address. A site's collector sends it in X-Webstat-Ip
# with the shared key; a beacon that comes straight from a browser only has
# the first X-Forwarded-For entry, which on cross.stream is the proxy's (see
# internal-ip).
def client-ip [req: record, keyed: bool]: nothing -> string {
  let given = ($req.headers | get -o x-webstat-ip | default "" | str trim)
  let forwarded = ($req.headers | get -o x-forwarded-for | default "" | split row "," | first | default "" | str trim)
  if $keyed and $given != "" { $given } else if $forwarded != "" { $forwarded } else { $req.trusted_ip? | default ($req.remote_ip? | default "") }
}

# An address that says nothing about the reader: empty, loopback or private.
# As of 2026-10-29 cross.stream's inner proxy overwrites X-Forwarded-For with
# the outer proxy's 10.x address and passes no remote_ip, so every reader
# arrives as the same address; hashing it would count everyone as one
# visitor, so no visitor is recorded until the platform passes the real IP.
def internal-ip [ip: string]: nothing -> bool {
  $ip == "" or ($ip =~ '^(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|::1$|f[cd][0-9a-f]{2}:)')
}


# The same self-declared bots folkets_counter drops.
const BOT = '(?i)bot|crawl|spider|slurp|externalhit|externalagent|curl|python|wget|headless|monitor|preview|scan|http|java|okhttp|axios|feed|rss|lighthouse|semrush|ahrefs|gpt|claude|perplexity|bytespider|petal|yandex|baidu'

try {
  # The stats service keeps the events in SQLite and reads the store in
  # batches (services/stats.nu); it reads attention.nu and config.nuon from
  # this checkout.
  ($"const HERE = '($HERE)'\nconst BUILD = '(random uuid)'\n" + (open --raw ($HERE | path join "services" "stats.nu")))
  | .append xs.service.webstat-stats.create --ttl "last:1" | ignore
  # It replaces the actor of the same name, which a burst could stop; a
  # store that still has the actor gets it terminated once.
  let actor = (try { .last xs.actor.webstat-stats.create } catch { null })
  let term = (try { .last xs.actor.webstat-stats.term } catch { null })
  if $actor != null and ($term == null or $term.id < $actor.id) {
    "" | .append xs.actor.webstat-stats.term | ignore
  }
  # The service imports lib.nu and reads config.nuon from this checkout.
  ($"const HERE = '($HERE)'\n" + (open --raw ($HERE | path join "services" "alerts.nu")))
  | .append xs.service.webstat-alerts.create --ttl "last:1" | ignore
} catch {|e|
  print -e $"webstat: could not register the services \(($e.msg)\)"
}

def settings []: nothing -> record { open $CONFIG }

# The sites in config.nuon: name -> {origins, base, name, spike, clicks, prints?}.
def sites []: nothing -> record { settings | get sites }

# The site an origin belongs to, or null.
def site-of [origin: string]: nothing -> any {
  sites | transpose site s | where {|r| $origin in $r.s.origins } | get -o 0.site
}

# The site a dashboard request asks for: `?site=`, else the first one.
def site-asked [req: record]: nothing -> string {
  let asked = ($req.query? | default {} | get -o site)
  let names = (sites | columns)
  if $asked in $names { $asked } else { $names | first }
}

# The board a page asks for: a site's name, or null for the overview.
def board-asked [req: record]: nothing -> any {
  let asked = ($req.query? | default {} | get -o site)
  if $asked in (sites | columns) { $asked } else { null }
}

# The secret: the collector key. It lives in the store,
# never in git; POST /admin/settings sets them (see the route).
def secrets []: nothing -> record {
  try { (.last webstat.settings).meta | default {} } catch { {} }
}

# The collector key, cached for ten seconds in http-nu's stor: looking it up
# in the store on every hit cost about 20 µs.
def secret-key []: nothing -> string {
  let db = (stor open)
  $db | query db "create table if not exists webstat_secret (key text, ts integer)" | ignore
  let now = (now-seconds)
  let row = ($db | query db "select key, ts from webstat_secret" | get -o 0)
  if $row != null and $now - $row.ts < 10 { return $row.key }
  let key = (secrets | get -o key | default "")
  $db | query db "delete from webstat_secret" | ignore
  $db | query db "insert into webstat_secret (key, ts) values (:k, :t)" -p {k: $key, t: $now} | ignore
  $key
}

def status [code: int, headers: record = {}]: any -> any {
  metadata set { merge {'http.response': {status: $code, headers: $headers}} }
}

def today []: nothing -> string {
  date now | date to-timezone Europe/Copenhagen | format date "%Y-%m-%d"
}

# Today's salt, kept in http-nu's in-memory stor only. A restart starts a new
# salt, so a visitor seen before and after a restart counts twice that day.
def salt [day: string]: nothing -> string {
  # `stor create` fails, uncatchably, once the table exists; SQL does not.
  let db = (stor open)
  $db | query db "create table if not exists webstat_salt (day text, salt text)" | ignore
  let found = ($db | query db "select salt from webstat_salt where day = :d" -p {d: $day})
  if ($found | is-empty) {
    let fresh = (random uuid)
    $db | query db "delete from webstat_salt" | ignore
    $db | query db "insert into webstat_salt (day, salt) values (:d, :s)" -p {d: $day, s: $fresh} | ignore
    $fresh
  } else {
    $found | first | get salt
  }
}

# When a keyed collector says the hit happened (X-Webstat-At, unix seconds),
# for a hit it queued while webstat did not answer; null otherwise. Up to a
# week back and never in the future.
def sent-at [req: record, keyed: bool]: nothing -> any {
  if not $keyed { return null }
  let at = (try { $req.headers | get -o x-webstat-at | default "" | into int } catch { null })
  let now = (now-seconds)
  if $at != null and $at <= $now and $now - $at <= 7 * 86400 { $at } else { null }
}

# True when this hit id (X-Webstat-Id from a collector) has arrived before;
# records it otherwise. Kept in http-nu's in-memory stor for two days, so a
# restart forgets them: a resend that crosses a restart can count twice.
def seen-before [id: string]: nothing -> bool {
  if $id !~ '^[A-Za-z0-9-]{8,64}$' { return false }
  let db = (stor open)
  $db | query db "create table if not exists webstat_hid (id text primary key, ts integer)" | ignore
  let now = (now-seconds)
  if ($db | query db "select 1 from webstat_hid where id = :i" -p {i: $id} | is-not-empty) { return true }
  $db | query db "insert into webstat_hid (id, ts) values (:i, :t)" -p {i: $id, t: $now} | ignore
  if ($now mod 100) == 0 { $db | query db "delete from webstat_hid where ts < :t" -p {t: ($now - 2 * 86400)} | ignore }
  false
}

# Browser and system from the user agent, coarse enough to say nothing about
# the person.
def agent [ua: string]: nothing -> record {
  let browser = (if ($ua =~ 'Edg/') { "Edge" } else if ($ua =~ 'OPR/|Opera') { "Opera" } else if ($ua =~ 'SamsungBrowser') { "Samsung" } else if ($ua =~ 'Firefox/') { "Firefox" } else if ($ua =~ 'Chrome/|CriOS/') { "Chrome" } else if ($ua =~ 'Safari/') { "Safari" } else { "Andet" })
  let system = (if ($ua =~ 'Android') { "Android" } else if ($ua =~ 'iPhone|iPad|iPod') { "iOS" } else if ($ua =~ 'Windows') { "Windows" } else if ($ua =~ 'Macintosh') { "macOS" } else if ($ua =~ 'Linux|CrOS') { "Linux" } else { "Andet" })
  {browser: $browser, system: $system}
}

# A short text from the beacon, trimmed; null when empty or not a string.
def text [v: any, max: int]: nothing -> any {
  if ($v | describe) != "string" { return null }
  let s = ($v | str replace -ar '\s+' ' ' | str trim)
  if $s == "" { null } else { $s | str substring 0..<($max) }
}

# A path on the site, or null.
def site-path [v: any]: nothing -> any {
  let p = (text $v 400)
  if $p != null and ($p starts-with "/") { $p } else { null }
}

def int-in [v: any, lo: int, hi: int]: nothing -> bool {
  ($v | describe) == "int" and $v >= $lo and $v <= $hi
}

# A front page teaser [path, module, place, headline?]: the module is one
# letter (f the showcase, k Kort nyt, a the archive bands, u Ugens
# eftertragtede, h Hot lige nu), the place counts from 1 within it. Null when
# malformed.
def teaser [s: any]: nothing -> any {
  if not ($s | describe | str starts-with "list") or ($s | length) not-in [3 4] { return null }
  let p = (site-path ($s | get 0))
  let mod = ($s | get 1)
  let pos = ($s | get 2)
  let title = (text ($s | get -o 3) 200)
  if $p == null or $p == "/" or $mod not-in [f k a u h] or not (int-in $pos 1 99) { null } else { [$p $mod $pos $title] | compact }
}

# Where a reader rested and stopped in an article, from a leave report:
#   depth  how far down the body the reader got, percent
#   at     where the reading line last rested, percent
#   rest   seconds resting in each 5 percent band of the body (20 numbers)
#   marks  landmarks in the body: [kind, position percent, label, seconds in
#          view while resting, clicked into (1/0)]; kinds v video, e other
#          embed, i image, q quote, t table, h subheading, a audio
# Fields that do not check out are left out.
def attention [b: record]: nothing -> record {
  let depth = ($b | get -o depth)
  let at = ($b | get -o at)
  let rest = ($b | get -o rest)
  let marks = ($b | get -o marks)
  let rest_ok = ($rest | describe | str starts-with "list") and ($rest | length) == 20 and ($rest | all {|x| int-in $x 0 7200 })
  let marks_ok = (if ($marks | describe | str starts-with "list") {
    $marks | first 12 | each {|k|
      if ($k | describe | str starts-with "list") and ($k | length) == 5 and ($k.0 in [v e i q t h a]) and (int-in $k.1 0 100) and (int-in $k.3 0 7200) and ($k.4 in [0 1]) {
        [$k.0 $k.1 (text $k.2 40 | default "") $k.3 $k.4]
      } else { null }
    } | compact
  } else { [] })
  {
    depth: (if (int-in $depth 0 100) { $depth } else { null })
    at: (if (int-in $at 0 100) { $at } else { null })
    rest: (if $rest_ok { $rest } else { null })
    marks: (if ($marks_ok | is-empty) { null } else { $marks_ok })
  } | compact
}

# The beacon's report, checked and trimmed: {kind, meta} or null when it is
# not something to store. `from json` can hand back a string for garbage, so
# the type is checked, not just caught.
def report []: any -> any {
  let raw = $in
  let b = (if ($raw | describe) == "nothing" { null } else { try { $raw | decode utf-8 | from json } catch { try { $raw | from json } catch { null } } })
  if not (($b | describe) | str starts-with "record") { return null }
  let path = (site-path ($b | get -o path))
  # /webstat-test is what a hand-made test request uses; it is never counted.
  if $path == null or ($path starts-with "/webstat-test") { return null }
  let view = ($b | get -o view | default "" | into string)
  let common = {path: $path, view: (if $view =~ '^[a-z0-9]{4,16}$' { $view } else { null })}
  let kind = ($b | get -o kind | default "view")
  match $kind {
    "view" => {
      let nid = ($b | get -o nid)
      let type = ($b | get -o type | default "" | into string)
      let ref = ($b | get -o ref | default "" | into string | str downcase)
      let device = ($b | get -o device | default "" | into string)
      let lang = ($b | get -o lang | default "" | into string)
      {kind: "pageview", meta: ($common | merge {
        title: (text ($b | get -o title) 200)
        from: (site-path ($b | get -o from))
        nid: (if ($nid | describe) == "int" and $nid > 0 { $nid } else { null })
        type: (if $type =~ '^[a-z_-]{1,40}$' { $type } else { null })
        ref: (if $ref =~ '^[a-z0-9.-]{1,120}$' { $ref } else { null })
        device: (if $device in [mobile tablet desktop] { $device } else { null })
        lang: (if $lang =~ '^[a-z]{2}(-[A-Za-z]{2})?$' { $lang } else { null })
      })}
    }
    "read" => {
      let depth = ($b | get -o depth)
      if $depth in [50 100] { {kind: "read", meta: ($common | merge {depth: $depth})} } else { null }
    }
    "leave" => {
      let s = ($b | get -o seconds)
      if ($s | describe) == "int" and $s >= 1 and $s <= 7200 {
        {kind: "leave", meta: ($common | merge {seconds: $s} | merge (attention $b))}
      } else { null }
    }
    "teasers" => {
      let seen = ($b | get -o seen)
      if ($seen | describe | str starts-with "list") {
        let ok = ($seen | first 80 | each {|s| teaser $s } | compact)
        if ($ok | is-empty) { null } else { {kind: "teasers", meta: ($common | merge {seen: $ok})} }
      } else { null }
    }
    "tclick" => {
      let t = (teaser [($b | get -o target) ($b | get -o mod) ($b | get -o pos)])
      if $t == null { null } else { {kind: "tclick", meta: ($common | merge {target: $t.0, mod: $t.1, pos: $t.2})} }
    }
    "search" => {
      let q = (text ($b | get -o q) 100)
      let hits = ($b | get -o hits)
      let more = ($b | get -o more)
      if $q == null { null } else {
        {kind: "search", meta: ($common | merge {
          q: $q
          hits: (if (int-in $hits 0 1000) { $hits } else { null })
          more: (if ($more | describe) == "bool" { $more } else { null })
        })}
      }
    }
    "click" => {
      let target = (text ($b | get -o target) 200)
      if $target != null { {kind: "click", meta: ($common | merge {target: $target})} } else { null }
    }
    _ => null
  }
}

# One site's figures from the stats service's latest summary, or null.
def stats [site: string]: nothing -> any {
  try { (.last webstat-stats.out).meta | get -o sites | get -o $site } catch { null }
}

def now-seconds []: nothing -> int { (date now | into int) // 1_000_000_000 }

# The view-model for a site's board; layout is in templates/board.html.
def board-data [site: string]: nothing -> record {
  let s = (stats $site | default {today: null, history: []})
  let now = (now-seconds)
  let recent = ($s | get -o recent | default [])
  let titles = ($s | get -o today.titles | default {})
  $s | merge {
    hot: (hot $recent $titles $now)
    now: (recent-count $recent $now 300)
    feed: ($s | get -o feed | default [] | each {|f|
      $f | merge {time: ($f.ts * 1_000_000_000 | into datetime | date to-timezone Europe/Copenhagen | format date "%H:%M")}
    })
    articles: ($s | get -o today.articles | default [] | each {|a| $a | merge {time: (clock $a.median)} })
    rendered: (date now | date to-timezone Europe/Copenhagen | format date "%H:%M:%S")
    site: ((sites | get $site) | insert id $site)
  }
}

# The view-model for the overview: one hot list and one feed for all sites,
# and every site's figures for today, the most read and the last 14 days;
# layout is in templates/overview.html.
def overview-data []: nothing -> record {
  let all = (try { (.last webstat-stats.out).meta | get -o sites | default {} } catch { {} })
  let now = (now-seconds)
  let cards = (sites | transpose id conf | each {|r|
    let s = ($all | get -o $r.id | default {})
    let t = ($s | get -o today)
    let recent = ($s | get -o recent | default [])
    let days = ($s | get -o history | default [] | first 13 | reverse
      | append (if $t == null { [] } else { [{day: $t.day, views: $t.views}] }))
    let top = ($days | get -o views | append 1 | math max)
    {
      id: $r.id
      name: $r.conf.name
      base: $r.conf.base
      clicks_label: $r.conf.clicks
      prints_label: ($r.conf | get -o prints)
      now: (recent-count $recent $now 300)
      views: ($t | get -o views | default 0)
      visitors: ($t | get -o visitors | default 0)
      clicks: ($t | get -o clicks | default 0)
      prints: ($t | get -o prints | default 0)
      hot: (hot $recent ($t | get -o titles | default {}) $now 10)
      paths: ($t | get -o paths | default [] | first 3)
      days: ($days | each {|d| {day: $d.day, views: $d.views, pct: ([($d.views * 100 // $top) 2] | math max)} })
    }
  })
  let feed = ($cards | each {|c|
    $all | get -o $c.id | get -o feed | default [] | each {|f| $f | merge {site: $c.name, base: $c.base} }
  } | flatten | sort-by ts --reverse | first 20 | each {|f|
    $f | merge {time: ($f.ts * 1_000_000_000 | into datetime | date to-timezone Europe/Copenhagen | format date "%H:%M")}
  })
  let hot = ($cards | each {|c|
    $c.hot | each {|h| $h | merge {base: $c.base, domain: ($c.base | str replace -r '^https?://(www\.)?' '')} }
  } | flatten | sort-by score --reverse | first 10)
  {
    cards: ($cards | reject hot)
    hot: $hot
    feed: $feed
    total: {
      now: ($cards | get now | math sum)
      views: ($cards | get views | math sum)
      visitors: ($cards | get visitors | math sum)
    }
    rendered: (date now | date to-timezone Europe/Copenhagen | format date "%H:%M:%S")
  }
}

# Every reading of the articles a site draws attention for (config.nuon's
# `attention`), not just today's: the view-model for templates/visual.html.
# It reads the site's leave and page view events from the first one, so it
# is made when the page is asked for, not on every new figure.
def visual-data [site: string]: nothing -> record {
  let conf = (sites | get $site)
  # The stats service makes the stories (services/stats.nu) and keeps them
  # in one frame per site, so the page only reads it.
  let v = (try { (.last $"webstat-visual.($site)").meta } catch { null })
  {
    stories: ($v | get -o stories | default [])
    site: ($conf | insert id $site)
    rendered: (date now | date to-timezone Europe/Copenhagen | format date "%H:%M:%S")
  }
}

# A site's board, or the overview when site is null.
def board [site: any]: nothing -> string {
  if $site == null {
    overview-data | .mj ($HERE | path join "templates" "overview.html")
  } else {
    board-data $site | .mj ($HERE | path join "templates" "board.html")
  }
}

# POST /hit, ahead of the router: building the list of every route on each
# request cost about 75 µs of the 256 a hit took, and reading config.nuon to
# find the site another 40 (measured 2026-11-15). `origins` is the origin ->
# site lookup made once when this file loads.
def hit [req: record, origins: record, body: any]: nothing -> any {
  let r = ($body | report)
  let origin = ($req.headers | get -o origin | default "")
  let site = ($origins | get -o $origin)
  let ua = ($req.headers | get -o user-agent | default "")
  let key = (secret-key)
  let keyed = $key != "" and (($req.headers | get -o x-webstat-key | default "") == $key)
  let cors = {"Access-Control-Allow-Origin": $origin, "Vary": "Origin"}
  if $site == null {
    "" | status 403
  } else if $r == null or $ua == "" or ($ua =~ $BOT) or ($req.headers | get -o sec-purpose | default "" | str contains "prefetch") {
    # Nothing worth storing; answer as if it were, so nothing retries.
    "" | status 204 $cors
  } else if $keyed and (seen-before ($req.headers | get -o x-webstat-id | default "")) {
    # A collector sending again what already arrived (its first try
    # timed out after webstat had stored it).
    "" | status 204 $cors
  } else {
    # A collector's queue sends a hit late with the time it happened.
    let at = (sent-at $req $keyed)
    let day = ($at | default (now-seconds) | into datetime --format '%s' | date to-timezone Europe/Copenhagen | format date "%Y-%m-%d")
    let stamp = {day: $day, ts: ($at | default (now-seconds))}
    let meta = (if $r.kind == "pageview" {
      let ip = (client-ip $req $keyed)
      # Only today's salt exists, so a late view from an earlier day has no visitor.
      let visitor = (if (internal-ip $ip) or $day != (today) { null } else { $"(salt $day)|($ip)|($ua)" | hash sha256 | str substring 0..15 })
      $r.meta | merge (agent $ua) | merge $stamp | merge {visitor: $visitor}
    } else {
      $r.meta | merge $stamp
    })
    "" | .append $"webstat.($site).($r.kind)" --meta ($meta | compact) | ignore
    "" | status 204 $cors
  }
}

# Every site's origins, origin -> site, read once when this file loads.
let ORIGINS = (open $CONFIG | get sites | items {|id, s| $s.origins | each {|o| {o: $o, id: $id} } } | flatten
  | reduce -f {} {|r, acc| $acc | insert $r.o $r.id })

{|req|
  # The body first, before anything else touches the pipeline.
  let body = $in
  if $req.method == "POST" and $req.path == "/hit" {
    hit $req $ORIGINS $body
  } else {
  $body | dispatch $req [

    # The hot list for a site's own block (folkets.dk fetches it through
    # nyt.php): articles only (a headline, not the front page or /abonnent)
    # with a score of at least 0.5, about one view in the last half hour.
    (route {method: "GET", path: "/api/hot"} {|req ctx|
      let s = (stats (site-asked $req) | default {})
      hot ($s | get -o recent | default []) ($s | get -o today.titles | default {}) (now-seconds) 20
      | where {|h| $h.score >= 0.5 and $h.title != null and $h.name != "/" and not ($h.name starts-with "/abonnent") and not ($h.name starts-with "/webstat-test") }
      | first 5
      | to json
      | metadata set { merge {'http.response': {headers: {"Content-Type": "application/json", "Access-Control-Allow-Origin": "*", "Cache-Control": "max-age=60"}}} }
    })

    # Sets the secret {key}. The first time anyone may; after that
    # only a request carrying the current key in X-Webstat-Key. The key must
    # be at least 32 characters.
    (route {method: "POST", path: "/admin/settings"} {|req ctx|
      let raw = $in
      let b = (try { $raw | decode utf-8 | from json } catch { try { $raw | from json } catch { null } })
      let current = (secrets | get -o key | default "")
      let allowed = $current == "" or (($req.headers | get -o x-webstat-key | default "") == $current)
      let key = ($b | get -o key | default "" | into string)
      if not $allowed {
        "" | status 403
      } else if not (($b | describe) | str starts-with "record") or ($key | str length) < 32 {
        "key (32+ characters) is required" | status 400 {"Content-Type": "text/plain"}
      } else {
        "" | .append webstat.settings --ttl "last:1" --meta {key: $key} | ignore
        # A new key holds at once, not after the ten-second cache.
        try { stor open | query db "delete from webstat_secret" | ignore }
        "" | status 204
      }
    })

    # What a phone shows when a push wakes its service worker: the latest
    # notice while it is fresh, else the morning report. The push itself
    # carries nothing; see push.nu.
    (route {method: "GET", path: "/api/notice"} {|req ctx|
      let notice = (try { (.last webstat.notice).meta } catch { null })
      if $notice != null and ((now-seconds) - $notice.ts) < 21600 {
        $notice | select title body url tag
      } else {
        let all = (try { (.last webstat-stats.out).meta | get -o sites | default {} } catch { {} })
        morning-report (sites) $all (today)
      } | to json | metadata set --content-type "application/json"
    })

    # Public by definition: it identifies this server to the push service.
    (route {method: "GET", path: "/api/push/key"} {|req ctx|
      {key: (push public-key)} | to json | metadata set --content-type "application/json"
    })

    # A browser handing over the endpoint it can be woken on. A new one gets
    # yesterday's report at once, which shows that push works.
    (route {method: "POST", path: "/api/push/subscribe"} {|req ctx|
      let raw = $in
      let b = (try { $raw | decode utf-8 | from json } catch { try { $raw | from json } catch { null } })
      let endpoint = (if (($b | describe) | str starts-with "record") { $b | get -o endpoint | default "" | into string } else { "" })
      if not (push valid-endpoint $endpoint) {
        "not a push endpoint" | status 400 {"Content-Type": "text/plain"}
      } else {
        if (push subscribe $endpoint) { push send $endpoint --ttl 3600 | ignore }
        "" | status 204
      }
    })

    (route {method: "GET", path: "/api/stats"} {|req ctx|
      stats (site-asked $req) | default {} | to json | metadata set --content-type "application/json"
    })

    (route {method: "GET", path: "/health"} {|req ctx| "ok" })

    # Every referrer a site's page views have had since the first, with the
    # first and last time it was seen: how campaign links (?fra=…) did over
    # the whole campaign, where /api/stats only has today. A full read of the
    # site's page views, so only for sites that set `campaigns: true`.
    (route {method: "GET", path: "/api/refs"} {|req ctx|
      let site = (site-asked $req)
      if not (sites | get $site | get -o campaigns | default false) {
        {error: "campaigns are not on for this site"} | to json | metadata set --content-type "application/json" | status 404
      } else {
        .cat -T $"webstat.($site).pageview"
        | each {|f| {ref: ($f.meta.ref? | default ""), ts: $f.meta.ts?} }
        | where ref != ""
        | group-by ref
        | items {|ref, rows| {
            ref: $ref
            views: ($rows | length)
            first: ($rows | get ts | math min)
            last: ($rows | get ts | math max)
          } }
        | sort-by last --reverse
        | to json | metadata set --content-type "application/json"
      }
    })

    # The stats and alerts services' lifecycle frames (active, invalid with
    # the error, replaced ...) and how far the stats have got (`last_out` is
    # the id of the last event folded into them), to see why the figures stop
    # moving while /hit still answers.
    (route {method: "GET", path: "/api/actor"} {|req ctx|
      let lifecycle = {|pattern| .cat -T $pattern | last 15 | each {|f| {topic: $f.topic, id: $f.id, meta: ($f.meta? | default {})} } }
      # The newest event: the newest of each site's and kind's latest frame,
      # indexed lookups rather than a read of every event.
      let last_event = (sites | columns | each {|s| [pageview read leave click teasers tclick search] | each {|k| try { .last $"webstat.($s).($k)" } catch { null } } } | flatten | compact | sort-by id | last 1 | get -o 0)
      {
        stats: (do $lifecycle "xs.service.webstat-stats.*")
        service: (do $lifecycle "xs.service.webstat-alerts.*")
        last_out: (try { (.last webstat-stats.out).meta.seen? } catch { null })
        last_event: (if $last_event == null { null } else { {topic: $last_event.topic, id: $last_event.id} })
      } | to json | metadata set --content-type "application/json"
    })

    # What the platform tells us about the caller (only ever the caller's own
    # address), to see which header carries the reader's IP behind the proxy.
    (route {method: "GET", path: "/whoami"} {|req ctx|
      {
        used: (try { client-ip $req false } catch {|e| $"error: ($e.msg)" })
        request: ($req | reject -o headers)
        header_names: ($req.headers? | default {} | columns)
        headers: ($req.headers? | default {} | select -o x-forwarded-for x-real-ip forwarded true-client-ip cf-connecting-ip x-client-ip via)
        nu: (version | get version)
      } | to json | metadata set --content-type "application/json"
    })

    # Live feed: the board as it stands at connect time (so a reconnect
    # repairs whatever was missed), then one patch per new figure.
    (route {method: "GET", path: "/updates"} {|req ctx|
      let site = (board-asked $req)
      .cat --follow --new -T "webstat-stats.out"
      | each {|f| board $site | to datastar-patch-elements }
      | prepend (board $site | to datastar-patch-elements)
      | to sse
    })

    # One patch and done, for a page coming back from the background.
    (route {method: "GET", path: "/refresh"} {|req ctx| board (board-asked $req) | to datastar-patch-elements | to sse })

    (route {method: "GET", path: "/"} {|req ctx|
      let site = (board-asked $req)
      {
        board: (board $site)
        site: $site
        visual: ($site != null and (sites | get $site | get -o attention) != null)
        sites: (sites | transpose id s | each {|r| {id: $r.id, name: $r.s.name} })
        datastar_js: (datastar-js)
      } | .mj ($HERE | path join "templates" "page.html")
    })

    # A site's articles from their first reading to now; a still page, made
    # when it is asked for.
    (route {method: "GET", path: "/visual"} {|req ctx|
      let site = (site-asked $req)
      {
        board: (visual-data $site | .mj ($HERE | path join "templates" "visual.html"))
        site: $site
        still: true
        visual: ((sites | get $site | get -o attention) != null)
        sites: (sites | transpose id s | each {|r| {id: $r.id, name: $r.s.name} })
        datastar_js: (datastar-js)
      } | .mj ($HERE | path join "templates" "page.html")
    })

    # What makes the page an installable app: the service worker, the manifest
    # and the icons.
    (route true {|req ctx| .static ($HERE | path join "public") $req.path })
  ]
  }
}
