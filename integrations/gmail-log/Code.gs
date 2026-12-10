/**
 * Anchor Gmail log: copies emails between this mailbox (info@) and Anchor's
 * known leads/clients into Anchor's conversation log (comms_log), so the
 * assistant and the Requests inbox see the whole conversation.
 *
 * Only messages to/from an address Anchor already knows (a lead or client)
 * are sent; Anchor gives that list itself. Messages Anchor sent (they carry
 * an X-Anchor-Log-Id header) are already logged and are skipped by Anchor.
 *
 * Setup (once): see README.md next to this file.
 */

var ANCHOR_URL = 'https://anchor-backend-1001439279043.us-central1.run.app/api/v1/integrations/gmail';
var LOOKBACK_MINUTES_FIRST_RUN = 60 * 24;  // first run copies the last day

function syncToAnchor() {
  var props = PropertiesService.getScriptProperties();
  var secret = props.getProperty('ANCHOR_GMAIL_LOG_SECRET');
  if (!secret) throw new Error('Set the ANCHOR_GMAIL_LOG_SECRET script property first.');

  var now = Math.floor(Date.now() / 1000);
  var since = Number(props.getProperty('LAST_SYNC') || (now - LOOKBACK_MINUTES_FIRST_RUN * 60));
  // overlap a few minutes so nothing is missed between runs; Anchor dedupes
  var after = since - 300;

  var addresses = call_(secret, '/addresses', {}).addresses || [];
  if (!addresses.length) { props.setProperty('LAST_SYNC', String(now)); return; }
  var known = {};
  addresses.forEach(function (a) { known[a.toLowerCase()] = true; });

  var threads = GmailApp.search('after:' + after + ' -in:spam -in:trash', 0, 200);
  var batch = [];
  threads.forEach(function (thread) {
    thread.getMessages().forEach(function (msg) {
      if (msg.getDate().getTime() / 1000 < after) return;
      var parties = [msg.getFrom(), msg.getTo(), msg.getCc()].join(',').toLowerCase();
      var involved = Object.keys(known).some(function (a) { return parties.indexOf(a) !== -1; });
      if (!involved) return;
      batch.push({
        messageId: msg.getHeader('Message-ID') || '',
        anchorLogId: msg.getHeader('X-Anchor-Log-Id') || '',
        from: msg.getFrom(),
        to: msg.getTo(),
        cc: msg.getCc(),
        subject: msg.getSubject(),
        date: msg.getDate().toUTCString(),
        body: (msg.getPlainBody() || '').slice(0, 20000)
      });
    });
  });

  for (var i = 0; i < batch.length; i += 50) {
    call_(secret, '/messages', { messages: batch.slice(i, i + 50) });
  }
  props.setProperty('LAST_SYNC', String(now));
}

function call_(secret, path, payload) {
  var body = JSON.stringify(payload);
  var ts = String(Math.floor(Date.now() / 1000));
  var raw = Utilities.computeHmacSha256Signature(ts + '.' + body, secret, Utilities.Charset.UTF_8);
  var hex = raw.map(function (b) { return ('0' + (b & 0xff).toString(16)).slice(-2); }).join('');
  var res = UrlFetchApp.fetch(ANCHOR_URL + path, {
    method: 'post',
    contentType: 'application/json',
    payload: body,
    headers: { 'X-Anchor-Timestamp': ts, 'X-Anchor-Signature': 'sha256=' + hex },
    muteHttpExceptions: true
  });
  if (res.getResponseCode() !== 200) {
    throw new Error('Anchor ' + path + ' returned ' + res.getResponseCode() + ': ' + res.getContentText());
  }
  return JSON.parse(res.getContentText());
}

/** run once by hand to start the 5-minute schedule */
function installTrigger() {
  ScriptApp.getProjectTriggers().forEach(function (t) { ScriptApp.deleteTrigger(t); });
  ScriptApp.newTrigger('syncToAnchor').timeBased().everyMinutes(5).create();
}
