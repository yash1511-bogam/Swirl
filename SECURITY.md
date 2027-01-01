# Security

## Reporting a vulnerability

Please don't open a public issue for a security problem.

Use **Report a vulnerability** on the repository's **Security** tab. Only the maintainer can read what you send there. Please include:

- the version of Swirl, and the system it runs on
- what happens, and what someone could do with it
- the steps, or a file, that show the problem

## How fast you get an answer

- **Within 3 days**, an answer that your report has arrived and is being looked at.
- **Within 10 days**, what we found: whether we can reproduce it, how serious we think it is, and what happens next.
- **Then at least once a week**, until it's fixed or settled.
- **A serious problem is fixed within 30 days** where that's possible. If it takes longer, we say why and agree on a new date with you.

## How findings are published

- The fix comes first. Everything that reaches `main` is released for the Mac, iPhone, iPad, Android and Swirl Server at the same
  time, and the release notes say that it fixes a security problem.
- Then we publish a security advisory on the repository: what was wrong, which versions it affects, which version fixes it, and
  what people should do. A serious problem also gets a CVE number.
- We name you and thank you there, unless you'd rather not be named.
- We publish no later than 90 days after your report, or earlier once the fix is out and people had time to update. We agree on the
  day with you, and you're free to publish your own write-up from then on.
- A problem that's already being used against people is published, with what people can do about it, as soon as we know enough.

## Research in good faith is welcome

If you look for security problems in Swirl in good faith and keep to the rules below, we consider that authorized. We won't take
legal action against you or ask anyone else to, also not under laws against breaking into computers or getting around protection,
and if someone else does, we'll say that your research was welcome.

- Test on your own devices, accounts, servers and torrents, or on ones whose owners have agreed.
- Don't touch other people's data, and stop and tell us if you come across some.
- Don't slow down or break services or people that aren't yours, such as public trackers, the DHT, other people's peers or cloud
  services. `Packages/TorrentKit/Interop` has a closed network with other clients and trackers for this, and the engine's tests
  need no internet at all.
- Don't share content that you have no right to share, also not to test.
- Report to us privately first, and give us the time above before you publish.

This only speaks for this project. It can't speak for the app stores, GitHub, the cloud services or the trackers you connect to.

## Supported versions

Only the [latest release](https://github.com/yash1511-bogam/Swirl/releases/latest) gets fixes.

## What's especially interesting

Anything that lets a torrent, a peer, a tracker, a feed, a link, a media file or a server:

- read, change or delete files that aren't its own
- run code, or leave the sandbox on a Mac
- get at saved passwords and keys
- install an update that isn't signed by Swirl
- make Swirl use much more memory, disk, connections or computing time than its limits allow
- get past what [the threat model](Docs/SECURITY-MODEL.md) says Swirl does

Also anything that lets another app on the same device use Swirl's local servers without being given an address, and anything
that lets someone control a Mac or Swirl Server without pairing, or a paired device or browser do more than its rights allow.

## What isn't a vulnerability

[The threat model](Docs/SECURITY-MODEL.md) lists what Swirl can't prevent, such as peers and trackers seeing your IP address, peer
encryption that doesn't prove who the other side is, or someone who can unlock your device. Reports about these are still welcome
as ideas, but they don't need the private way.

Problems in yt-dlp, FFmpeg, QuickJS, Python or Sparkle themselves belong to those projects. Tell us as well if Swirl ships an
affected version, or if its way of isolating them doesn't hold.

## No audit yet

No independent experts have examined Swirl's security yet. The threat model says what the audit will cover and how its findings
will be handled. Once it's done, its report will be published and linked here.
