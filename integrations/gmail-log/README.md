# Anchor Gmail log (info@rplandscaping.org)

Copies every email between info@ and a known lead or client into Anchor's
conversation log, every 5 minutes. It runs inside the info@ Google account
as a Google Apps Script, so no Google credentials ever leave that account.

1. Signed in as info@rplandscaping.org, open https://script.google.com and
   create a new project named "Anchor Gmail log".
2. Replace `Code.gs` with this folder's `Code.gs` and save.
3. Project Settings (gear) → Script properties → add
   `ANCHOR_GMAIL_LOG_SECRET` = the same value as the backend's
   `GMAIL_LOG_SECRET` (Secret Manager: `gmail-log-secret`).
4. Back in the editor, pick `installTrigger` and click Run. Approve the
   permissions (read Gmail, connect to an external service).
5. Pick `syncToAnchor` and Run once to test. Check Executions for errors.

What gets sent: only messages whose From/To/Cc include an address Anchor
already has as a lead or client (Anchor provides the list). Anchor drops
anything it can't match and never stores it.
