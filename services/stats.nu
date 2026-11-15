# Today's figures and history per site, written to `webstat-stats.out`
# (ttl last:1, `sites.<site>`), so the dashboard reads one frame. serve.nu
# registers this as xs.service.webstat-stats and puts
# `const HERE = '<checkout>'` and `const BUILD = '<uuid>'` in front of it.
#
# The events are kept in SQLite (http-nu's in-memory `stor`), one row each,
# and the figures are SQL over today's rows. Until 2026-11-15 they were a
# fold in Nushell that cost about 4 ms an event and grew dearer through the
# day; an insert costs a few microseconds and a summary a few milliseconds,
# however busy the day. The store stays the only truth: the tables are a
# cache of the last week, dropped and filled again each time the service
# starts. Each closed day is written once as a summary frame,
# `webstat-day.<site>.<day>` (ttl last:1, written again if a late hit
# changes it), and the history is read from those, so it reaches back as far
# as the summaries do while a restart only reads eight days of events.
#
# It reads the store in batches with `.cat --after <cursor>`, never through a
# live subscription, which a burst of hits overran when this was an xs actor
# (2026-11-15): falling behind only makes the next batch bigger, and nothing
# can be skipped. It writes nothing until it has caught up, then at most
# once a second for the sites that had events.
#
# What counts: the day comes from the frame's meta (set by the server in
# Copenhagen time), and a site's today is the latest day it has events for.
# Rows older than 7 days before a site's today are deleted; the dashboard
# shows the 30 newest summaries. A page view whose `from` is the front page is a front page
# click, and the reading of that view (read events and leave by the same
# view id) is counted per article as what the teaser led to.
use ($HERE | path join "attention.nu") *

const BATCH = 2000
const KINDS = [pageview read leave click teasers tclick search]
const COLS = [id site day kind ts path view title ref device browser system type visitor frm depth seconds target mod pos q qkey hits more extra]

def db []: nothing -> any { stor open }

# The smallest frame id at a time (unix ms). xs ids are scru128: a 128-bit
# number in 25 base-36 characters whose top 48 bits are the time in
# milliseconds, so ids sort in time order and `.cat --after` this id skips
# every frame from before it. The number is ms * 2^80, made digit by digit
# because Nushell's integers have 64 bits.
def id-at [ms: int]: nothing -> string {
  let chars = ("0123456789abcdefghijklmnopqrstuvwxyz" | split chars)
  # Base-36 digits, least significant first.
  mut d = []
  mut n = $ms
  while $n > 0 { $d = ($d | append ($n mod 36)); $n = $n // 36 }
  for _ in 1..80 {
    mut carry = 0
    mut next = []
    for x in $d {
      let v = $x * 2 + $carry
      $next = ($next | append ($v mod 36))
      $carry = $v // 36
    }
    if $carry > 0 { $next = ($next | append $carry) }
    $d = $next
  }
  let pad = (25 - ($d | length))
  ($d | reverse | each {|x| $chars | get $x } | str join) | fill -a right -c "0" -w 25
}

# The BUILD stamp of the newest create of this service, or "".
def newest-build []: nothing -> string {
  try {
    .cas (.last xs.service.webstat-stats.create).hash | lines | first 2 | parse "const BUILD = '{b}'" | get -o 0.b | default ""
  } catch { "" }
}

def q [sql: string, params: record = {}]: nothing -> list {
  db | query db $sql -p $params
}

def setup []: nothing -> nothing {
  let d = (db)
  for t in [ws_ev ws_seen] { $d | query db $"drop table if exists ($t)" | ignore }
  $d | query db $"create table ws_ev \(($COLS | each {|c| if $c in [ts depth seconds hits more pos] { $'($c) integer' } else { $'($c) text' } } | str join ', ')\)" | ignore
  $d | query db "create table ws_seen (id text, site text, day text, path text, mod text, pos integer, title text)" | ignore
  $d | query db "create index ws_ev_day on ws_ev (site, day, kind)" | ignore
  $d | query db "create index ws_ev_ts on ws_ev (site, kind, ts)" | ignore
  $d | query db "create index ws_ev_view on ws_ev (site, day, view)" | ignore
  $d | query db "create index ws_seen_day on ws_seen (site, day)" | ignore
}

def text-or-null [v: any]: nothing -> any {
  if $v == null { null } else { $v | into string }
}

# Stores one frame. Returns its site and day, or null for a frame that is
# not an event.
def store [f: record]: nothing -> any {
  let p = ($f.topic | split row ".")
  let kind = ($p | last)
  if ($p | length) != 3 or ($p | first) != "webstat" or $kind not-in $KINDS { return null }
  let m = ($f.meta? | default {})
  let day = ($m | get -o day | default "")
  if $day == "" { return null }
  let site = ($p | get 1)
  let path = ($m | get -o path | default "/")
  let blank = ($COLS | reduce -f {} {|c, acc| $acc | insert $c null })
  let base = ($blank | merge {id: $f.id, site: $site, day: $day, kind: $kind, ts: ($m | get -o ts), path: $path, view: ($m | get -o view)})
  let row = (match $kind {
    "pageview" => ($base | merge {
      title: ($m | get -o title), ref: ($m | get -o ref), device: ($m | get -o device), browser: ($m | get -o browser)
      system: ($m | get -o system), type: ($m | get -o type), visitor: ($m | get -o visitor), frm: ($m | get -o from)
    })
    "read" => ($base | merge {depth: ($m | get -o depth)})
    "leave" => ($base | merge {seconds: ($m | get -o seconds), extra: ($m | select -o depth at rest marks | compact | to json --raw)})
    "click" => ($base | merge {target: (text-or-null ($m | get -o target))})
    "tclick" => ($base | merge {target: (text-or-null ($m | get -o target)), mod: (text-or-null ($m | get -o mod)), pos: ($m | get -o pos)})
    "search" => {
      let q = ($m | get -o q | default "")
      $base | merge {q: $q, qkey: ($q | str lowercase), hits: ($m | get -o hits), more: (if ($m | get -o more | default false) { 1 } else { 0 })}
    }
    _ => $base
  })
  let d = (db)
  $d | query db $"insert into ws_ev \(($COLS | str join ',')\) values \(($COLS | each {|c| $':($c)' } | str join ',')\)" -p $row | ignore
  if $kind == "teasers" {
    for s in ($m | get -o seen | default []) {
      $d | query db "insert into ws_seen (id, site, day, path, mod, pos, title) values (:id, :site, :day, :path, :mod, :pos, :title)" -p {
        id: $f.id, site: $site, day: $day, path: ($s | get -o 0), mod: (text-or-null ($s | get -o 1)), pos: ($s | get -o 2), title: ($s | get -o 3)
      } | ignore
    }
  }
  {site: $site, day: $day}
}

# Rows {name, views} as a record name -> views.
def to-record [rows: list]: nothing -> record {
  $rows | reduce -f {} {|r, acc| $acc | upsert ($r.name | into string) $r.views }
}

def median [xs: list]: nothing -> any {
  if ($xs | is-empty) { null } else { $xs | math median | into int }
}

def pct [a: int, b: int]: nothing -> any {
  if $b == 0 { null } else { [($a * 100 // $b) 100] | math min }
}

def total [rows: list]: nothing -> int {
  $rows | reduce -f 0 {|r, acc| $acc + $r.views }
}

# Count of one pageview column for a day, most first.
def top [site: string, day: string, col: string, n: int, where_: string = ""]: nothing -> list {
  q $"select ($col) as name, count\(*\) as views from ws_ev where site = :s and day = :d and kind = 'pageview' and ($col) is not null ($where_) group by ($col) order by views desc, min\(rowid\) limit :n" {s: $site, d: $day, n: $n}
}

# The latest title of each path on a day: a page view's, else a teaser's.
def titles [site: string, day: string]: nothing -> record {
  let teased = (q "select path as name, title as views from ws_seen where rowid in (select min(rowid) from ws_seen where site = :s and day = :d and title is not null group by path)" {s: $site, d: $day})
  let viewed = (q "select path as name, title as views from ws_ev where rowid in (select max(rowid) from ws_ev where site = :s and day = :d and kind = 'pageview' and title is not null group by path)" {s: $site, d: $day})
  (to-record $teased) | merge (to-record $viewed)
}

# The latest leave of each page view on a day.
def leaves [site: string, day: string]: nothing -> list {
  q "select view, path, seconds, extra from ws_ev where rowid in (select max(rowid) from ws_ev where site = :s and day = :d and kind = 'leave' and view is not null group by view)" {s: $site, d: $day}
  | each {|l| {view: $l.view, path: $l.path, seconds: $l.seconds} | merge ($l.extra | default "{}" | from json) }
}

# What /visual needs of one day for the paths a site draws (its
# `attention` pattern): views and the latest title per path, and the latest
# leave of each view that carries the measurements. Written per closed day
# as webstat-vday.<site>.<day>, and for today in the service's output, so
# /visual never reads the raw events.
def visual-day [site: string, day: string, only: string]: nothing -> record {
  let views = (q "select path as name, count(*) as views from ws_ev where site = :s and day = :d and kind = 'pageview' group by path" {s: $site, d: $day} | where {|r| $r.name =~ $only })
  let tl = (titles $site $day)
  {
    day: $day
    views: (to-record $views)
    titles: ($views | reduce -f {} {|r, acc| let t = ($tl | get -o $r.name); if $t == null { $acc } else { $acc | insert $r.name $t } })
    leaves: (leaves $site $day | where {|l| $l.path =~ $only and ($l.rest? | default null) != null } | reject view)
  }
}

# What decides each path's story in one /visual day: its views, title and
# number of measured leaves, as text per path.
def path-sigs [v: record]: nothing -> record {
  let lp = ($v.leaves | group-by path)
  $v.views | columns | append ($lp | columns) | uniq | reduce -f {} {|p, acc|
    $acc | insert $p ({n: ($v.views | get -o $p), t: ($v.titles | get -o $p), l: ($lp | get -o $p | default [] | length)} | to json --raw)
  }
}

# One article's story for /visual from every /visual day: where its readers
# rested and stopped (attention.nu), its views, title and first day.
def story [path: string, days: list]: nothing -> any {
  let at = (attention-of ($days | each {|d| $d.leaves | where path == $path } | flatten))
  if $at == null { return null }
  let seen = ($days | where {|d| ($d.views | get -o $path) != null })
  {
    name: $path
    title: ($days | each {|d| $d.titles | get -o $path } | compact | last 1 | get -o 0)
    views: ($seen | reduce -f 0 {|d, acc| $acc + ($d.views | get $path) })
    since: ($seen | get -o 0.day)
  } | merge $at
}

# Every closed day of a site still in the cache, newest first: the daily
# summaries are made from these.
def history [site: string, day: string]: nothing -> list {
  let p = {s: $site, d: $day}
  let days = (q "select day, sum(kind = 'pageview') as views, count(distinct visitor) as visitors, sum(kind = 'click' and target is not null and target not like '/print/%') as clicks, sum(kind = 'click' and target like '/print/%') as prints, sum(kind = 'search' and qkey != '') as searches from ws_ev where site = :s and day < :d group by day order by day desc" $p)
  if ($days | is-empty) { return [] }
  let tops = (q "select day, path, n from (select day, path, count(*) as n, row_number() over (partition by day order by count(*) desc, min(rowid)) as r from ws_ev where site = :s and day < :d and kind = 'pageview' group by day, path) where r <= 5 order by day, r" $p | group-by day)
  $days | each {|r|
    let t = (titles $site $r.day)
    {
      views: $r.views, visitors: $r.visitors, clicks: $r.clicks, prints: $r.prints, searches: $r.searches
      top: ($tops | get -o $r.day | default [] | each {|x| {name: $x.path, views: $x.n, title: ($t | get -o $x.path)} })
      day: $r.day
    }
  }
}

# One site's summary for the dashboard, in the shape the server reads.
def summarize [site: string, id: string, hist: list, only: any]: nothing -> record {
  let day = (q "select max(day) as d from ws_ev where site = :s" {s: $site} | get 0.d)
  let p = {s: $site, d: $day}
  let tl = (titles $site $day)
  let titled = {|rows| $rows | each {|r| $r | insert title ($tl | get -o $r.name) } }
  let ls = (leaves $site $day)
  let by_path = ($ls | group-by path)
  let paths = (top $site $day path 500)
  let reads = (q "select path, sum(depth = 50) as r50, sum(depth = 100) as r100 from ws_ev where site = :s and day = :d and kind = 'read' group by path" $p | reduce -f {} {|r, acc| $acc | insert $r.path $r })
  let clicks_from = (q "select path as name, count(*) as views from ws_ev where site = :s and day = :d and kind = 'click' and (target is null or target not like '/print/%') group by path order by views desc, min(rowid)" $p)
  let prints = (q "select path as name, count(*) as views from ws_ev where site = :s and day = :d and kind = 'click' and target like '/print/%' group by path order by views desc, min(rowid)" $p)
  let targets = (q "select target as name, count(*) as views from ws_ev where site = :s and day = :d and kind = 'click' and target is not null and target not like '/print/%' group by target order by views desc, min(rowid)" $p)

  # Per article (a path with a headline, not the front page): views, the
  # share that read halfway and to the end, median seconds visible and
  # support clicks from it.
  let cf = (to-record $clicks_from)
  let pr = (to-record $prints)
  let articles = ($paths | first 30 | where {|r| $r.name != "/" and ($tl | get -o $r.name) != null } | first 15 | each {|r|
    let rd = ($reads | get -o $r.name | default {r50: 0, r100: 0})
    {
      name: $r.name
      title: ($tl | get $r.name)
      views: $r.views
      read50: ([(($rd.r50 + $rd.r100) * 100 // $r.views) 100] | math min)
      read100: ([($rd.r100 * 100 // $r.views) 100] | math min)
      median: (median ($by_path | get -o $r.name | default [] | each {|l| $l.seconds }))
      clicks: ($cf | get -o $r.name | default 0)
      prints: ($pr | get -o $r.name | default 0)
    }
  })

  # Attention in the most read articles that have measurements, or in the
  # most read of the paths the site asks for.
  let pool = (if $only == null { $articles } else {
    $paths | where {|r| $r.name =~ $only and ($tl | get -o $r.name) != null } | each {|r| {name: $r.name, title: ($tl | get $r.name), views: $r.views} }
  })
  let attended = ($pool | each {|a|
    let at = (attention-of ($by_path | get -o $a.name | default []))
    if $at == null { null } else { {name: $a.name, title: $a.title, views: $a.views} | merge $at }
  } | compact | first 6)

  # Front page teasers: seen (a second in view), clicked, and what the click
  # led to (views arriving from the front page, their reading).
  let fronted = "select view from ws_ev where site = :s and day = :d and kind = 'pageview' and frm = '/' and path != '/' and view is not null"
  let front_views = (q $fronted $p | each {|r| $r.view } | reduce -f {} {|v, acc| $acc | upsert $v true })
  let front_in = (to-record (q "select path as name, count(*) as views from ws_ev where site = :s and day = :d and kind = 'pageview' and frm = '/' and path != '/' and view is not null group by path" $p))
  let front_reads = (q $"select path, sum\(depth = 50\) as r50, sum\(depth = 100\) as r100 from ws_ev where site = :s and day = :d and kind = 'read' and view in \(($fronted)\) group by path" $p | reduce -f {} {|r, acc| $acc | insert $r.path $r })
  let front_leaves = ($ls | where {|l| ($front_views | get -o $l.view) != null } | group-by path)
  let seen = (to-record (q "select path as name, count(*) as views from ws_seen where site = :s and day = :d group by path" $p))
  let at = (to-record (q "select path as name, mod || coalesce(pos, '') as views from ws_seen where rowid in (select max(rowid) from ws_seen where site = :s and day = :d group by path)" $p))
  let tclicks = (to-record (q "select target as name, count(*) as views from ws_ev where site = :s and day = :d and kind = 'tclick' and target is not null group by target" $p))
  let teasers = ($seen | columns | append ($tclicks | columns) | uniq | each {|path|
    let s = ($seen | get -o $path | default 0)
    let c = ($tclicks | get -o $path | default 0)
    let arrived = ($front_in | get -o $path | default 0)
    let fr = ($front_reads | get -o $path | default {r50: 0, r100: 0})
    let fl = ($front_leaves | get -o $path | default [])
    {
      name: $path
      title: ($tl | get -o $path)
      at: ($at | get -o $path)
      seen: $s
      clicks: $c
      ctr: (if $s == 0 { null } else { ($c * 1000 // $s) / 10 })
      arrived: $arrived
      read50: (pct ($fr.r50 + $fr.r100) $arrived)
      read100: (pct $fr.r100 $arrived)
      median: (median ($fl | each {|l| $l.seconds }))
      # Clicks that turned into reading: halfway or a minute with it.
      good: ($fl | where {|l| ($l.depth? | default 0) >= 50 or $l.seconds >= 60 } | length)
    }
  } | sort-by seen clicks --reverse | first 20)
  # The module a teaser sits in: each showcase place on its own, the other
  # modules as one.
  let modkey = "case when mod = 'f' then 'f' || coalesce(pos, '') else mod end"
  let mod_seen = (to-record (q $"select ($modkey) as name, count\(*\) as views from ws_seen where site = :s and day = :d and mod is not null group by name" $p))
  let mod_clicks = (to-record (q $"select ($modkey) as name, count\(*\) as views from ws_ev where site = :s and day = :d and kind = 'tclick' and mod is not null group by name" $p))
  let modules = ($mod_seen | columns | append ($mod_clicks | columns) | uniq | each {|k|
    let s = ($mod_seen | get -o $k | default 0)
    let c = ($mod_clicks | get -o $k | default 0)
    {mod: $k, seen: $s, clicks: $c, ctr: (if $s == 0 { null } else { ($c * 1000 // $s) / 10 })}
  } | sort-by mod)

  # The words in lower case are the key; the latest spelling, result count
  # and next page are kept, since the index changes.
  let searches = (q "select e.q as q, g.n as n, e.hits as hits, e.more as more from (select qkey, count(*) as n, max(rowid) as last from ws_ev where site = :s and day = :d and kind = 'search' and qkey != '' group by qkey) g join ws_ev e on e.rowid = g.last order by g.n desc, g.last" $p
    | each {|r| $r | update more ($r.more == 1) })
  let totals = (q "select sum(kind = 'pageview') as views, count(distinct visitor) as visitors from ws_ev where site = :s and day = :d" $p | get 0)
  let latest = (q "select max(ts) as t from ws_ev where site = :s and kind = 'pageview'" {s: $site} | get 0.t | default 0)

  {
    updated: $id
    today: {
      day: $day
      views: ($totals.views | default 0)
      visitors: $totals.visitors
      clicks: (total $targets)
      paths: (do $titled ($paths | first 20))
      articles: $articles
      attention: $attended
      teasers: $teasers
      modules: $modules
      titles: $tl
      refs: (top $site $day ref 10)
      devices: (top $site $day device 3)
      browsers: (top $site $day browser 6)
      systems: (top $site $day system 6)
      types: (top $site $day type 6)
      click_targets: ($targets | first 6)
      clicks_from: (do $titled ($clicks_from | first 6))
      prints: (total $prints)
      prints_from: (do $titled ($prints | first 6))
      subscribe_from: (do $titled (top $site $day frm 6 "and path = '/abonnent'"))
      searches: ($searches | first 25)
      search_count: ($searches | reduce -f 0 {|r, acc| $acc + $r.n })
      search_zero: ($searches | where hits == 0 | reduce -f 0 {|r, acc| $acc + $r.n })
    }
    recent: (q "select path, ts, ref from ws_ev where site = :s and kind = 'pageview' and ts > :t order by rowid" {s: $site, t: ($latest - 3600)})
    feed: (q "select path, title, ref, device, ts from ws_ev where site = :s and kind = 'pageview' and ts is not null order by rowid desc limit 15" {s: $site})
    history: $hist
    visual: (if $only == null { null } else { visual-day $site $day $only })
  }
}

{
  run: {||
    let only = (open ($HERE | path join "config.nuon") | get sites | items {|id, s| {id: $id, only: ($s | get -o attention)} }
      | reduce -f {} {|r, acc| $acc | insert $r.id $r.only })
    setup
    # The daily summaries already in the store: site -> day -> figures.
    let stored = (try { .cat -T "webstat-day.*" } catch { [] } | each {|f| $f.meta | reject -o service_id })
    mut summaries = ($stored | reduce -f {} {|m, acc| $acc | upsert $m.site (($acc | get -o $m.site | default {}) | upsert $m.day ($m | reject site)) })
    # Without any, every closed day is summarized once from the raw events,
    # read from the first frame. After that only the last eight days are
    # read: the week a late hit may still change, and a day of margin.
    # Per site and day, a hash of the /visual day last written.
    let vstored = (try { .cat -T "webstat-vday.*" } catch { [] } | each {|f| $f.meta | reject -o service_id })
    let vhash0 = ($vstored | reduce -f {} {|m, acc| $acc | upsert $m.site (($acc | get -o $m.site | default {}) | upsert $m.day ($m | reject site | to json --raw | hash md5)) })
    # A site that draws articles but has no /visual days yet needs the
    # whole store read once as well.
    let vmissing = ($only | items {|site, o| if $o != null and ($vhash0 | get -o $site) == null { $site } } | compact)
    mut vhash = $vhash0
    # /visual: the closed days per site (site -> day -> visual day), the
    # stories made from them and today, and the paths whose story must be
    # made again. Only those are recomputed, so the page reads a finished
    # webstat-visual.<site> frame instead of working through every leave.
    mut vdays = ($vstored | reduce -f {} {|m, acc| $acc | upsert $m.site (($acc | get -o $m.site | default {}) | upsert $m.day ($m | reject site)) })
    let vpaths0 = ($vstored | reduce -f {} {|m, acc| $acc | upsert $m.site (($acc | get -o $m.site | default []) | append ($m.views | columns) | append ($m.leaves | get -o path | default []) | uniq) })
    mut vdirty = $vpaths0
    mut vsig = {}
    mut vday_of = {}
    mut stories = {}
    mut vwritten = 0
    let full = ($stored | is-empty) or ($vmissing | is-not-empty)
    mut cursor = (if $full { id-at 0 } else { id-at (((date now | into int) // 1_000_000) - 8 * 86_400_000) })
    mut live = false
    mut written = 0
    mut dirty: list<string> = []
    # Per site: {day, rows}, the history last made; dropped when a late
    # event lands on a closed day, so it is made again.
    mut hist = {}
    # Per site: the today of the last pass. A closed day is summarized only
    # if it was within the week before it, so a day whose raw events were
    # partly read or already deleted is never written over.
    mut seen_day = {}
    mut outs = {}
    mut asked = false
    mut pass = 0
    loop {
      # xs starts a service from the create that was there when the store
      # opened, and a create serve.nu appends while the server starts does
      # not replace it (seen 2026-11-15): every deploy ran the version
      # before. Ending the service does not help either, since xs restarts
      # it from the same create. A create appended while it runs does
      # replace it, so a service whose BUILD stamp is not the newest
      # create's appends that create once more, and xs swaps it in.
      $pass += 1
      if not $asked and ($pass mod 50) == 1 and (newest-build) not-in [$BUILD ""] {
        try { .cas (.last xs.service.webstat-stats.create).hash | .append xs.service.webstat-stats.create --ttl "last:1" | ignore }
        $asked = true
      }
      # The pause comes back from the try and is slept outside it: xs stops a
      # service by interrupting it, and a catch around the sleep swallowed
      # the interrupt, so a new version was never started (2026-11-15).
      let pause = (try {
        # An id is made when a hit arrives and the frame is written a moment
        # later, so under a burst a frame with a smaller id can land after a
        # read has passed it, and `--after` would never see it (11 of 18,000
        # in a test, 2026-11-15). Frames younger than a quarter of a second
        # are left for the next pass; a frame is written within milliseconds
        # of getting its id.
        let read = (.cat -T "webstat.*" --after $cursor --limit $BATCH)
        let horizon = (id-at (((date now | into int) // 1_000_000) - 250))
        let batch = ($read | where id < $horizon)
        for f in $batch {
          let r = (store $f)
          if $r != null {
            $dirty = ($dirty | append $r.site | uniq)
            let h = ($hist | get -o $r.site)
            if $h != null and $r.day != $h.day { $hist = ($hist | reject $r.site) }
          }
        }
        if ($batch | is-not-empty) { $cursor = ($batch | last | get id) }
        let caught_up = ($read | length) < $BATCH or ($batch | is-empty)
        # The first time it has caught up is the end of the replay.
        if $caught_up and not $live { $live = true }
        let now = ((date now | into int) // 1_000_000_000)
        # Close the days each site has left behind: write their summaries,
        # and drop raw rows older than the week a late hit may still reach.
        for site in $dirty {
          let day = (q "select max(day) as d from ws_ev where site = :s" {s: $site} | get 0.d)
          let h = ($hist | get -o $site)
          if $h == null or $h.day != $day {
            let prev = ($seen_day | get -o $site)
            let lowest = (if $prev != null { q "select date(:d, '-7 day') as d" {d: $prev} | get 0.d } else if $full { "0000" } else { q "select date(:d, '-7 day') as d" {d: $day} | get 0.d })
            mut sm = ($summaries | get -o $site | default {})
            for c in (history $site $day) {
              if $c.day >= $lowest and ($sm | get -o $c.day) != $c {
                "" | .append $"webstat-day.($site).($c.day)" --ttl "last:1" --meta ($c | insert site $site) | ignore
                $sm = ($sm | upsert $c.day $c)
              }
              let o = ($only | get -o $site)
              if $c.day >= $lowest and $o != null {
                let v = (visual-day $site $c.day $o)
                let hv = ($v | to json --raw | hash md5)
                if ($vhash | get -o $site | get -o $c.day) != $hv {
                  "" | .append $"webstat-vday.($site).($c.day)" --ttl "last:1" --meta ($v | insert site $site) | ignore
                  $vhash = ($vhash | upsert $site (($vhash | get -o $site | default {}) | upsert $c.day $hv))
                  $vdays = ($vdays | upsert $site (($vdays | get -o $site | default {}) | upsert $c.day $v))
                  $vdirty = ($vdirty | upsert $site (($vdirty | get -o $site | default []) | append (path-sigs $v | columns) | uniq))
                }
              }
            }
            $summaries = ($summaries | upsert $site $sm)
            q "delete from ws_ev where site = :s and day < date(:d, '-7 day')" {s: $site, d: $day} | ignore
            q "delete from ws_seen where site = :s and day < date(:d, '-7 day')" {s: $site, d: $day} | ignore
            $hist = ($hist | upsert $site {day: $day, rows: ($sm | values | sort-by day --reverse | first 30)})
            $seen_day = ($seen_day | upsert $site $day)
          }
        }
        if $live and ($dirty | is-not-empty) and ($caught_up or $now - $written >= 1) {
          for site in $dirty {
            $outs = ($outs | upsert $site (summarize $site $cursor ($hist | get $site | get rows) ($only | get -o $site)))
            let vt = ($outs | get $site | get -o visual)
            if $vt != null {
              let sig = (path-sigs $vt)
              let old = ($vsig | get -o $site | default {})
              let changed = (if ($vday_of | get -o $site) != $vt.day {
                $sig | columns | append ($old | columns)
              } else {
                $sig | items {|p, x| if ($old | get -o $p) != $x { $p } } | compact
              })
              $vdirty = ($vdirty | upsert $site (($vdirty | get -o $site | default []) | append $changed | uniq))
              $vsig = ($vsig | upsert $site $sig)
              $vday_of = ($vday_of | upsert $site $vt.day)
            }
          }
          "" | .append webstat-stats.out --ttl "last:1" --meta {updated: $cursor, seen: $cursor, sites: $outs} | ignore
          $dirty = []
          $written = $now
        }
        # Make the stories of the paths that changed, at most every five
        # seconds, and write each site's as one frame for /visual.
        if $live and $now - $vwritten >= 5 {
          for site in ($vdirty | items {|k, ps| if ($ps | is-not-empty) and ($only | get -o $k) != null { $k } } | compact) {
            let vt = ($outs | get -o $site | get -o visual)
            let days = ($vdays | get -o $site | default {} | values | where {|d| $vt == null or $d.day != $vt.day } | append (if $vt == null { [] } else { [$vt] }) | sort-by day)
            mut st = ($stories | get -o $site | default {})
            for p in ($vdirty | get $site) { $st = ($st | upsert $p (story $p $days)) }
            $stories = ($stories | upsert $site $st)
            "" | .append $"webstat-visual.($site)" --ttl "last:1" --meta {updated: $cursor, stories: ($st | values | compact | sort-by n --reverse)} | ignore
            $vdirty = ($vdirty | upsert $site [])
          }
          $vwritten = $now
        }
        # Caught up, it looks again five times a second, so a hit is on the
        # dashboard about half a second after it arrived.
        if $caught_up { 200ms } else { 0sec }
      } catch {|e|
        # An interrupt is xs stopping the service: let it end.
        if ($e.msg | str lowercase | str contains "interrupt") { error make {msg: $e.msg} }
        print -e $"webstat-stats: ($e.msg)"
        5sec
      })
      sleep $pause
    }
  }
}
