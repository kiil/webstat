<?php

/**
 * @file
 * First-party collector for webstat on docujai.com, deployed as
 * public_html/nyt.php. Made after klimaleksikon.dk's.
 *
 * The beacon from docujai_webstat/js/webstat.js posts here, on the site's own
 * domain, so ad blockers that stop requests to other hosts leave it alone.
 * The request is answered at once (204) and then passed on to
 * https://webstat.kiil.cross.stream/hit together with the reader's IP (the
 * remote address; docujai.com is served directly) and the key in
 * ~/.webstat-key (/var/www/docujai.com). webstat hashes the IP with a daily
 * salt and stores neither.
 *
 * Calls to webstat give up after one second, so an outage there never ties
 * up the PHP processes Drupal needs. A hit webstat did not take (no answer,
 * or a 5xx) is not lost: it goes into ~/.webstat-queue, one JSON line each,
 * with the time it happened and an id. Every later hit that gets through
 * sends up to 50 queued ones after itself, oldest first, with X-Webstat-At
 * (so webstat counts it on the right day) and X-Webstat-Id (so a hit sent
 * twice is counted once). The queue holds at most a week and 20 MB; past
 * that the oldest are dropped, which is the one place a hit can still be
 * lost. The queue holds the reader's IP and user agent until it is sent.
 *
 * Not a Drupal script: a plain PHP file that LiteSpeed serves directly. POST
 * requests are never cached by LiteSpeed or Cloudflare.
 */

const WEBSTAT = 'https://webstat.kiil.cross.stream';
const ORIGINS = ['https://docujai.com', 'https://www.docujai.com'];

header('Cache-Control: no-store');

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
  http_response_code(405);
  exit;
}

// Same-origin POSTs carry Origin in current browsers; fall back to Referer.
$origin = $_SERVER['HTTP_ORIGIN'] ?? '';
if ($origin === '' && !empty($_SERVER['HTTP_REFERER'])) {
  $parts = parse_url($_SERVER['HTTP_REFERER']);
  $origin = ($parts['scheme'] ?? '') . '://' . ($parts['host'] ?? '');
}
if (!in_array($origin, ORIGINS, TRUE)) {
  http_response_code(403);
  exit;
}
$body = (string) file_get_contents('php://input', FALSE, NULL, 0, 4096);
$ua = (string) ($_SERVER['HTTP_USER_AGENT'] ?? '');
$ip = (string) ($_SERVER['REMOTE_ADDR'] ?? '');
$purpose = (string) ($_SERVER['HTTP_SEC_PURPOSE'] ?? '');

// Answer the reader first; forwarding happens after the response is sent.
http_response_code(204);
if (function_exists('litespeed_finish_request')) {
  litespeed_finish_request();
}
elseif (function_exists('fastcgi_finish_request')) {
  fastcgi_finish_request();
}

if ($body === '' || $ua === '') {
  exit;
}
$key = trim((string) @file_get_contents(dirname(__DIR__) . '/.webstat-key'));
$hit = [
  'id' => bin2hex(random_bytes(12)),
  'at' => time(),
  'origin' => $origin,
  'body' => $body,
  'ua' => $ua,
  'ip' => $ip,
  'purpose' => $purpose,
];

if (webstat_send($hit, $key, FALSE)) {
  webstat_drain($key);
}
else {
  webstat_queue([$hit], TRUE);
}

/**
 * Sends one hit to webstat. TRUE when webstat took it or refused it for good
 * (any answer below 500); FALSE when it should be tried again.
 */
function webstat_send(array $hit, string $key, bool $late): bool {
  $headers = [
    'Content-Type: text/plain',
    'Origin: ' . $hit['origin'],
    'User-Agent: ' . $hit['ua'],
    'X-Webstat-Key: ' . $key,
    'X-Webstat-Ip: ' . $hit['ip'],
    'X-Webstat-Id: ' . $hit['id'],
  ];
  if ($late) {
    $headers[] = 'X-Webstat-At: ' . $hit['at'];
  }
  if ($hit['purpose'] !== '') {
    $headers[] = 'Sec-Purpose: ' . $hit['purpose'];
  }
  $ch = curl_init(WEBSTAT . '/hit');
  curl_setopt_array($ch, [
    CURLOPT_POST => TRUE,
    CURLOPT_POSTFIELDS => $hit['body'],
    CURLOPT_HTTPHEADER => $headers,
    CURLOPT_RETURNTRANSFER => TRUE,
    CURLOPT_TIMEOUT => 1,
  ]);
  curl_exec($ch);
  $code = (int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
  curl_close($ch);
  return $code > 0 && $code < 500;
}

function webstat_queue_file(): string {
  return dirname(__DIR__) . '/.webstat-queue';
}

/**
 * Adds hits to the queue (or, with $append FALSE, replaces it), keeping it
 * within a week and 20 MB.
 */
function webstat_queue(array $hits, bool $append): void {
  $fp = @fopen(webstat_queue_file(), 'c+');
  if ($fp === FALSE || !flock($fp, LOCK_EX)) {
    return;
  }
  $lines = [];
  if ($append) {
    $lines = array_filter(explode("\n", stream_get_contents($fp)));
  }
  foreach ($hits as $hit) {
    $lines[] = json_encode($hit);
  }
  $week = time() - 7 * 86400;
  $lines = array_values(array_filter($lines, function ($l) use ($week) {
    $h = json_decode($l, TRUE);
    return is_array($h) && ($h['at'] ?? 0) >= $week;
  }));
  while ($lines && strlen(implode("\n", $lines)) > 20 * 1024 * 1024) {
    array_shift($lines);
  }
  ftruncate($fp, 0);
  rewind($fp);
  fwrite($fp, $lines ? implode("\n", $lines) . "\n" : '');
  fflush($fp);
  flock($fp, LOCK_UN);
  fclose($fp);
}

/**
 * Sends up to 50 queued hits, oldest first, and stops at the first that
 * fails. Only one request drains at a time; the others skip it.
 */
function webstat_drain(string $key): void {
  $file = webstat_queue_file();
  if (!is_file($file) || filesize($file) === 0) {
    return;
  }
  $lock = @fopen($file . '.lock', 'c');
  if ($lock === FALSE || !flock($lock, LOCK_EX | LOCK_NB)) {
    return;
  }
  $fp = fopen($file, 'r');
  flock($fp, LOCK_SH);
  $lines = array_filter(explode("\n", stream_get_contents($fp)));
  flock($fp, LOCK_UN);
  fclose($fp);
  $sent = 0;
  foreach (array_slice($lines, 0, 50) as $line) {
    $hit = json_decode($line, TRUE);
    if (is_array($hit) && !webstat_send($hit, $key, TRUE)) {
      break;
    }
    $sent++;
  }
  if ($sent > 0) {
    // Remove what was sent from the queue as it is now: hits may have been
    // added while these were sent.
    $fp = fopen($file, 'c+');
    flock($fp, LOCK_EX);
    $now = array_values(array_filter(explode("\n", stream_get_contents($fp))));
    $done = array_flip(array_slice($lines, 0, $sent));
    $left = array_filter($now, function ($l) use ($done) { return !isset($done[$l]); });
    ftruncate($fp, 0);
    rewind($fp);
    fwrite($fp, $left ? implode("\n", $left) . "\n" : '');
    fflush($fp);
    flock($fp, LOCK_UN);
    fclose($fp);
  }
  flock($lock, LOCK_UN);
  fclose($lock);
}
