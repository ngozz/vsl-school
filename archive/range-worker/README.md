# Range worker (shelved)

Not deployed and not used by the app. Kept for reference only.

Workers static assets (the media CDN) ignore HTTP `Range` and always return
the whole file as `200`. That's why iOS downloads a video before playing it,
and why the school player only unlocks seeking once a video is fully buffered.

This folder holds a small Worker that would add a `/stream/*` path answering
`Range` with `206`, while `/videos/*` stays plain static assets. It was dropped
to keep the CDN simple:

- every `/stream/*` request runs the script, so it counts toward the Free
  plan's 100k requests/day (over the limit, those requests fail);
- the Free plan allows 10 ms of CPU per request, and deep seeks into the
  largest (~22 MB) school videos were never measured on Cloudflare.

`node worker.test.mjs` tests it locally against `../../data/videos`.
`SAMPLE=<file>.mp4` picks a specific video. `wrangler.jsonc` is the config it would deploy with.
