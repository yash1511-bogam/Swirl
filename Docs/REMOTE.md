# Remote control

A Swirl server (an always-on computer) does the work, and phones, tablets and other computers control it.
This document describes the connection between them: how devices find and pair with a server, how they prove who they are,
the language they speak, and what the server refuses. It's the description that Linux and Android build to.

Everything here is in `Packages/TorrentKit/Sources/RemoteKit`, for both sides. The module doesn't know the engine: the server
hands every call to a handler, which is the same dispatcher that the Android bridge has, and publishes the same events. What's
built and what isn't is listed at the end.

In short:

- **Off until someone turns it on**, and then only for the home network. Going further is a choice, with VPN and Tailscale first.
- **TLS 1.3, always, in both directions.** Each side shows a certificate for its own key, and each one checks the other's key
  itself: the SHA-256 of its SubjectPublicKeyInfo, which the device got from the QR code or proved with the typed code.
- **Pairing** by a QR code with a secret that works once and for five minutes, or by an eight-digit code with CPace.
- **The bridge's language.** Calls have the method names and JSON arguments of `Docs/MOBILE.md`, states and events have the
  names and contents of its events. Each device has rights, and the server checks every call against them.
- **Only what changed.** A state comes whole once, then as JSON Merge Patches, with sequence numbers.

## Where things are

| File | What's in it |
| --- | --- |
| `Protocol.swift` | Versions, capabilities, the TLS protocol name, the service type, the exporter label, the default port |
| `Frames.swift`, `JSONValue.swift` | Frames on the connection, and the strict JSON reader and writer |
| `Link.swift` | `RemoteLink` (an encrypted connection and what TLS proved about it), `RemoteConnector`, a link in memory |
| `RemoteServer.swift` | The server: greeting, pairing, rights, calls, states, devices, limits (`RemoteServer`, `RemoteGate`) |
| `RemoteClient.swift` | The device: `RemotePairing`, `RemoteConnection` (one connection), `RemoteClient` (one server, kept connected) |
| `Pairing.swift`, `CPace.swift`, `Curve25519Field.swift` | The QR code, the typed code, CPace with X25519 and SHA-512, Elligator 2 |
| `Rights.swift` | Rights, the table of methods, the folders that devices may name |
| `MergePatch.swift` | RFC 7396, and how each topic's lists travel |
| `Addresses.swift`, `Limits.swift`, `Redaction.swift`, `Devices.swift` | Who may connect, limits and waits, what's never sent, the list of devices |
| `Certificate.swift` | The self-signed certificate, the fingerprint, and a key in software for systems without a keychain |
| `WebGuard.swift` | The rules for the web page that a server will offer to browsers |
| `RemoteEngine.swift` | Joins a `RemoteServer` to the bridge's dispatcher, the same on every host: calls, events, streams |
| `ConnectionForm.swift` | A server's cloud connection from afar (`RemoteConnectionForm`): what a device sends with `cloud.connect`, the server's check before its engine reads it, the answer, the fingerprint to compare, and what the `cloud` state says of a connection for its form |
| `Streams.swift` | What a device plays from the server, read through the connection (`RemoteStreams`) |
| `PeerKey.swift`, `SoftwareKey+Sealing.swift` | The check of the other side's key where Swirl makes it itself, and a server's key sealed with its other secrets |
| `RemoteGates.swift` | The gates of several servers behind one listener, as Swirl Server has a server for each person |
| `MulticastDNS.swift` | DNS messages, read strictly, and the answers for one service in the home network (RFC 6762, RFC 6763) |
| `Linux/` | TLS 1.3 with OpenSSL (`SocketIdentity`, `SocketListener`, `SocketConnector`, and `SocketWebContext` for a web page) over the C shim in `Packages/TorrentKit/Linux/COpenSSL`, and the responder that announces Swirl Server (`ServiceAnnouncer`) |
| `Apple/` | TLS with Network.framework, the identity in the keychain, Bonjour |
| `Tests/RemoteKitTests` | Everything above, including the CPace test vectors |

## The connection

### TLS

- TCP, port 7443 unless the person chose another, and **TLS 1.3 only**. The TLS protocol name (ALPN) is `swirl-remote`; a
  connection that agreed on anything else is closed.
- **No session tickets, no resumption, no early data (0-RTT).** Every connection has a full handshake, so a recorded one can't be
  played again.
- **Both sides show a certificate**: self-signed X.509 version 3, a P-256 key, ECDSA with SHA-256, the subject and issuer
  `CN=Swirl` (no names of people or devices), valid from a day before it was made until 31 December 9999 (`99991231235959Z`),
  basic constraints critical without CA, key usage critical with digital signature only, extended key usage server and client.
  `RemoteCertificate.make` builds it.
- **What's checked is the key, nothing else**: the SHA-256 of the DER SubjectPublicKeyInfo of the first certificate, which for a
  P-256 key is `3059301306072a8648ce3d020106082a8648ce3d030107034200` followed by the 65 bytes `04 ‖ X ‖ Y`. Neither the chain, nor
  dates, nor names are looked at, and keys of another kind are refused. TLS itself proves that the other side has the private key.
- **The device** accepts only the key from pairing (`wrongServer` otherwise). Only pairing by a typed code accepts any key at first,
  because CPace then proves it.
- **The server** requires a certificate, and lets a handshake finish only for a paired key, or while a pairing code is open and
  during the five minutes after one was used (so a second device can be told that it was).
- After the handshake, both sides take 32 bytes from the **TLS exporter** (RFC 8446, section 7.5) with the label
  `EXPORTER-Swirl-Remote` and no context. This `binding` is the same on both ends of one connection and different on every other.
  Pairing proofs are bound to it.

### Frames

```
frame   = length (4 bytes, big-endian, counts kind and payload) ‖ kind (1 byte) ‖ payload
kind 1  = message: one UTF-8 JSON object
other   = skipped; a later version only sends them after both named the capability
```

- A length of 0 is an error. A frame longer than allowed is refused as soon as its length has arrived, before anything of it is
  kept: 16 KB until the server knows the device, 4 MB after that. The server sends at most 16 MB; a larger answer becomes the
  error `tooLarge`. A device takes up to 32 MB.
- JSON follows RFC 8259 strictly: valid UTF-8, no name twice in an object, nesting at most 32 deep, numbers at most 40 characters.
  Whole numbers are integers. Members that a side doesn't know are ignored.
- Anything that can't be read ends the connection with `bye` `invalid`, and counts as a failed try (see Limits).

### Messages

Every message is an object with a `type`. Binary values (keys, shares, proofs) are base64.

| Type | From | Members | |
| --- | --- | --- | --- |
| `hello` | device | `versions` [Int], `capabilities` [String], `device` {name, system, app}, `intent` "pair" | First message; within 10 seconds |
| `welcome` | server | `version`, `capabilities`, `server` {id, name, version, addresses}, `limits` {message, calls}, and either `device` {id, name, rights}, `methods` [String], `topics` [String], or `pairing` ["secret", "code"] | |
| `pair` | device | `method` "secret" with `proof`, or "code" with `share` | |
| `pairStep` | server | `share`, `confirm` | Code only |
| `pairConfirm` | device | `confirm` | Code only |
| `paired` | server | `device`, `methods`, `topics`, `server` | The connection is now the device's |
| `call` | device | `id` Int, `method`, `arguments` {}, `once` | |
| `answer` | server | `id`, and `ok` (any JSON, null for nothing) or `error` {code, message, detail} | |
| `watch`, `unwatch`, `resync` | device | `topics` [String] | |
| `state` | server | `topic`, `seq`, `value` | A whole state |
| `change` | server | `topic`, `seq`, `base`, `patch` | A merge patch from `base` to `seq` |
| `event` | server | `topic`, `value` | Something that happened once |
| `device` | server | `device`, `methods` | The device's rights changed |
| `ping`, `pong` | both | `n` | |
| `bye` | both | `reason`, and `versions` with `version` | Ends the connection |

Reasons of `bye`: `version` (no version in common; `versions` says which the server speaks), `unknown` (the server doesn't know
the device and nobody is pairing), `removed`, `expired`, `used`, `wrongCode`, `pairing`, `limits`, `invalid`, `timeout`, `shutdown`,
`leaving`.

### Versions

The device lists the versions it speaks, and the server takes the highest one that both have. There's version 1 so far.

- A new version only adds: messages, members, capabilities, methods. What a side doesn't know, it leaves alone.
- Both sides keep speaking a version for at least a year after the next one comes out, so an app that isn't updated and a server
  that is (or the other way round) still understand each other.
- `capabilities` are what both have beyond the minimum of the version: `patch` (states as merge patches), `once` (calls that
  are sent again aren't done twice), `code` (pairing by code), `stream` (playing through the connection). The welcome has those
  that both sides named.
- The welcome lists the `methods` that the device may call on this server, so the app can leave out what an older server lacks.

### Calls

- `id` is a number of the device's choosing, higher than the one before on the same connection. One that isn't ends the connection
  with `invalid`: nothing can be sent twice on one connection.
- At most 16 calls run at the same time for a connection, and 600 a minute for a device (60 at once after a quiet time). More
  get the error `busy`.
- `once` is a key of the call's own, at most 64 characters, such as a UUID. The server keeps the answer for 10 minutes (up to 1,024
  for each paired device). When the same key comes again, from any connection of the device, the answer is the first one's, and the call isn't done
  again; one that's still running is waited for. The same key with another method is the error `invalid`. `RemoteClient` gives every
  call a key, and sends a call once more when its connection ended before the answer. Calls that only need `look`, and pieces of
  streams, keep no answer: they change nothing, so asking again is the same.
- Errors have a code that both sides agree on, words for people, and sometimes a detail:

| Code | Meaning |
| --- | --- |
| `forbidden` | The device's rights don't include this |
| `forbiddenFolder` | A path outside the allowed folders |
| `unknownMethod` | Not a method that devices may call, or not one this server has; `detail` is its name |
| `invalid` | An argument that's missing or wrong; `detail` is its name |
| `busy` | Too many calls |
| `tooLarge` | The answer would be larger than 16 MB |
| anything else | What the engine threw, named as the Android bridge names it (`notFound`, `serverChanged`, …) |

The device shows its own words for RemoteKit's codes, in its own language, and the server's words for the engine's.

- **No passwords, ever.** Before anything leaves the server (answers, errors, states, events), every member whose name contains
  password, passphrase, passwd, secret, credential, privatekey, apikey, accesskey, accesstoken, refreshtoken, sessiontoken,
  authorization, cookie or bearer (in any case, without separators) is taken out, unless its value is true or false, which only
  says whether one is saved, such as an SSH jump server's `hasPassword`. The password of every address such as
  `ftp://anna:secret@nas/` is taken out too. Cloud accounts are sent without their credentials anyway (`CloudAccountInfo`). Tracker addresses are
  sent as they are; for private torrents they hold a key of their own, so only pair devices that may see them.

### Rights

| Right | May also |
| --- | --- |
| `look` | see transfers, details, downloads, web downloads, feeds, uploads, cloud accounts and settings, what seeding from the cloud would read, what the time plans do over a week, the history, the bans, the extra trackers, the backups and the diagnostics report; leave the server |
| `add` | add torrents, magnet links, feed items, video or audio from websites and web downloads, and ask what a link is, which files a page links to and how much temporary space a torrent needs on its way to the cloud |
| `control` | pause, resume, remove from the list, prioritize, rename, move between allowed folders, change files, trackers and peers, browse and play the cloud, retry and cancel uploads, compare and clear the files that arrived; pause, resume and try again web downloads, move them in the queue, limit their speed, and give them checksums, mirrors, sign-ins and new links; ban a transfer's peer, and load the blocklists and the extra trackers again |
| `manage` | change settings, feeds and cloud accounts, delete data and files, create torrents, upload files, manage the paired devices; remove web downloads and start them over, and have the server visit an address in its own network; the route with the proxy's password, the blocklists, bans and every transfer's trackers, the counts it keeps; make, restore and repair backups, and move in from other apps |

Each right includes the ones above it. A new device gets the rights of the code it paired with (`control` unless the person chose
otherwise), and the person can change them at any time.

| Right | Methods (of `Docs/MOBILE.md`, and RemoteKit's own) |
| --- | --- |
| `look` | `settings.get`, `torrent.details`, `cloud.accounts`, `remote.leave`, `cloudSeeding.estimate`, `category.list`, `feed.rule.list`, `rule.preview`, `rule.checkPattern`, `rule.history`, `rule.export`, `feed.opml.export`, `category.preview`, `previewName`, `suggest`; `queue.timeline`, `history.get`, `ban.list`, `trackers.extraList`, `backup.state`, `backup.health`, `diagnostics.report` |
| `add` | `torrent.inspect`, `torrent.space`, `torrent.add`, `torrent.addMagnet`, `media.info`, `media.add`, `media.cancelLookups`, `feed.download`; `web.inspect`, `links`, `pageLinks`, `add`, `addMetalink`, `addPage` |
| `control` | `torrent.resume`, `pause`, `stop`, `forceStart`, `recheck`, `reannounce`, `resumeAll`, `pauseAll`, `remove`, `setLabels`, `setPriority`, `setSequential`, `setLimits`, `setSeedingGoals`, `setFilePriorities`, `rename`, `renameFile`, `move`, `moveInQueue`, `addTracker`, `removeTracker`, `addPeer`, `streamURL`; `media.pause`, `resume`, `retry`, `remove`, `removeFinished`, `playURL`; `feed.refresh`, `refreshAll`, `refreshDue`, `markRead`, `markAllRead`; `cloud.list`, `playURL`, `stopPlaying`, `retryUpload`, `cancelUpload`, `capabilities`, `space`, `search`; `uploads.compare`, `clear`; `stream.read`, `stream.close`, `stream.conversions` (and the playing methods' `convert` and `start`); `category.assign`, `change`, `moveTransfers`, `relabel`, `undo`, `cancel`, `dismiss`; `unfinished.remember`, `look`; `sync.preview`, `run`, `cancel`; `web.pause`, `resume`, `retry`, `pauseAll`, `resumeAll`, `move`, `setSpeedLimit`, `addChecksum`, `setSignIn`, `addMirror`, `replaceLink`; `check.pause`, `check.resume`; `torrent.setSuperSeeding`, `removeWebSeed`, `setWebSeedEnabled`, `setWebSeedsEnabled`; `ban.add`, `blocklist.update`, `trackers.updateExtraList` |
| `manage` | `settings.set`, `torrent.create`, `feed.add`, `remove`, `setFilter`, `setInterval`, `rule.save`, `rule.remove`, `rule.setEnabled`, `rule.move`, `rule.clearHistory`, `rule.resetEpisodes`, `opml.import`, `login.set`, `login.remove`, `cloud.connect` (with its `trusts`), `remove`, `createFolder`, `delete`, `rename`, `move`, `copy`, `share`, `upload`, `remote.devices`, `remote.removeDevice`, `remote.setRights`, `remote.invite`; `category.add`, `save`, `remove`, `reorder`, `saveRule`, `removeRule`, `reorderRule`, `setFallback`, `setSkip`, `replace`; `unfinished.remove`, `removeSwirls`; `sync.add`, `update`, `remove`; `web.remove`, `removeFinished`, `startOver`; `torrent.addWebSeed`, since a web seed is an address for the server to visit; `route.setProxy`, `useInterface`, `pickVPN`, `addException`, `test`, `stopTest`; `blocklist.add`, `import`, `remove`, `setEnabled`; `ban.lift`, `liftAll`; `trackers.replace`; `history.delete`; `mobileData.reset`; `portMapping.retry`; `reachability.check`; `backup.create`, `open`, `restore`, `close`, `cancel`, `makeCopy`, `setPassword`, `export`, `repair`; `import.detect`, `scan`, `preview`, `makeCategories`, `run`, `close` |
| never | `app.samples`, `app.network`, `app.memoryPressure`, `app.memoryUsage`, `app.cameToFront` (they describe the device itself, and what its system tells the app), `pairingCode.start`, `finish`, `cancel` (the device's own pairing with a server, whose secret never leaves it), the `ssh.` methods (the device's own sign-in to SFTP servers: the person's answers, and the keys and signatures of its Keystore), `torrent.file` (a torrent file comes with its trackers' logins), `media.share`, `media.unshare` (they work on its own files), `feed.rule.import` (a file of rules can name any folder), `unfinished.review`, `unfinished.close` (they open the list on the server's own screen), `web.reveal` (it shows a file on the server's screen), `web.open`, `web.offerPage`, `web.takeOffer`, `web.dismissOffer` (they open the server's screens; a device reads a page's links with `web.pageLinks` and adds them with `web.addPage`), `conditions.report`, `route.networks` and the `watch.` methods (what Android measures and reads of its own device), `route.relay` (the password of the device's own relay), `history.export` (a file in the server's cache: a device makes the same file from `history.get` with `HistoryEntry.file`), `backup.platform` (the app's own choices) |

- `torrent.remove` with `deleteData` or `deleteFiles`, `media.remove` with `deleteFile`, and `sync.run` with `confirmed` (which replaces and
  deletes what its plan shows), need `manage`. So do `web.inspect`, `web.pageLinks`, `web.add`, `web.addMetalink`, `web.addPage` and `web.replaceLink` with
  `typed`: a typed address may be on the server or in its own network (or its cloud's, such as 169.254.169.254), which only a device that
  manages may have the server visit; without it, the server refuses such addresses as for any link from elsewhere. Removing a web download
  needs `manage` in any case, since one that isn't finished always takes what it loaded with it.
- **The server's own pages.** Time plans and their conditions are the setting `queue`, watched folders `watchedFolders`, both by
  `settings.set`. `trackers.updateExtraList` with an `address` needs `manage`, since that's an address for the server to visit. Three rules
  hold whatever the device's rights (RemoteKit's `FromAfar.swift`):
  - A backup made from afar is always encrypted: `backup.create` without a `password` that isn't empty is `invalid` (`password`), so what it
    holds is never in the clear on the server's disk, wherever it goes from there. It's written into an allowed folder and never sent
    through the connection. An automatic copy (`backup.makeCopy`) goes where the server keeps them, as it would by itself, encrypted when
    the server has a password for them. `backup.open` reads a file in an allowed folder (`path`), or an automatic copy by its file name
    (`copy`), since their folder is the server's own.
  - A restore and an import bring back what a file names: a backup's transfers, web downloads, settings and feeds' rules, another app's
    transfers. They're `confined` (`backup.restore`, `import.preview`, `import.run`): the server hands the engine its allowed folders as
    `allowedFolders`, whatever the device sent, and no other call gets that argument. The engine then keeps everything inside them
    (`Backup+FromAfar.swift`): a folder that's inside already stays, one the device mapped goes where it said, every other one of a transfer
    goes to `fallbackFolder` (or the usual download folder, or the first allowed folder), a setting that names a folder outside them is left
    out, a watched folder outside them doesn't come back, and a feed rule's place outside them is taken out, so it downloads to the usual place.
    A folder outside them that no mapping can hold, such as `/` itself, ends the call with `forbiddenFolder` before anything comes back.
  - What a restore brings for the settings and feeds only goes in place when the engine starts. On Swirl Server, once `backup.restore`
    or `import.run` succeeded and the `backups` state says `waitsForRestart`, the server starts that person's engine again at once
    (`EngineRestart` in ServerCore, `Supervisor.restart`): the engine stops and saves its transfers as when the server stops, and starts
    without the wait after a crash. The answer then has `restarts` true and `needsRestart` false. It doesn't while the server stops,
    while the engine isn't running, or while it makes a backup, a torrent or another restore or import, or
    moves files in the cloud, which a new start would cut off: then `needsRestart` stays true, `restarts` is false, and `restartLater` is
    `stopping`, `notRunning` or `busy`. Meanwhile the `backups` state says `restarting`, and every call gets the error `restarting`:
    the check and the call's place among those under way are one step, so a call either gets that error or the restart waits for it.
    One that finishes while the engine starts again already, after another restore, goes in with that start, which only stops the
    engine after it answered: its answer has `restarts` and `restartUnderWay` true, and `needsRestart` false.
  - `diagnostics.report` from afar is the server's report about itself: the server leaves out the `app`, `system` and `device` that the device
    sends, the host describes itself (Swirl Server its version, Linux release, processor, memory and cores), and every text of the answer comes
    back without web, e-mail and IP addresses and paths, which become `[address]` and `[path]` (`Redaction.withoutAddresses`).
- A device may name itself as a transfer's peer without `manage`: `torrent.addPeer` whose `host` is the address its connection comes
  from, with a port from 1024 on, reaches the engine without `internetOnly` (`RemoteMethods.namesItself`, OwnPeer.swift). That's how a
  device that hands a transfer to the server ("Send To") stays its peer in the home network both are in. Nobody else in the server's
  network can be named that way, nor a loopback address or one of the server's own, so a connection through a proxy on the server
  gets nothing from it.
- **A server's cloud connections** are added, changed and tested from afar with `cloud.connect`, and removed with `cloud.remove`, both
  `manage` whatever they carry. A connection's address, such as a NAS in the server's own network, is the engine's to reach, so only
  a device that may have the server visit its own network can name one; with `control` a device browses and plays the connections that
  a manager added, as it does a feed's links. Before the engine reads any of it, the server checks the form (`RemoteConnectionForm.check`
  in ConnectionForm.swift): every field is text of at most 4 KB (a private key 64 KB), with no line break or other control character that
  a server would read as the end of a command, at most 32 fields, a certificate of at most 32 KB and 16 authorities, and no
  `ssh.deviceKey` but null: a key in a device's secure hardware only signs on that device, and the server would look for one of its
  own by that name. What's wrong is the error `invalid` with its name, such as `values.host`. A new connection takes the `id` the device
  sent, so that a second try after the server's key was compared, or after a lost answer, is the same one. An SFTP server that's new
  or whose key changed is the error `unknownServer`, `serverKeyChanged` or `wrongFingerprint` with its key's fingerprint in `detail`,
  and nothing about the person was sent; the device shows it and sends the same form again with `trusts`. Nothing that signs in comes
  back: the answer is the connection without its credentials.
- **Addresses from a device that doesn't manage stay on the internet.** `media.info`, `media.add`, `torrent.add`, `torrent.addMagnet`,
  `torrent.addTracker` and `torrent.addPeer` name addresses for the server to visit (`RemoteMethod.visits`). From a device with `add`
  or `control`, the server hands them to the engine with `internetOnly: true`, whatever the device sent (`RemoteMethod.limited`).
  The engine then refuses this device and the networks around it: loopback, private, link-local, shared (100.64/10), unique local,
  multicast, IPv4 inside IPv6 (mapped, NAT64, 6to4) as that IPv4 address, the server's own addresses, names that only a local network
  has (`nas`, `*.local`, `*.localhost`, …), names the system would read as numbers (`127.1`, `0x7f.1`), and names with such an address
  (NetworkRoute's `Nearby`). The device hears `localDestination`, or `badDestination` for what's no web address. It holds after name
  lookups and redirects too:
  - A video's page has to be an HTTP or HTTPS address. yt-dlp and FFmpeg go through the relay as `mediaTools-internet`, which checks
    where every connection went, and nothing goes around it to `localhost` (`LocalRelay.access(for:keepingToTheInternet:)`). The item
    keeps that (`MediaItem.keepsToTheInternet`) for every retry, and plays only from a web address: where the device says it plays from
    isn't taken, and the server looks that up itself.
  - A tracker is marked (`ResumeState.internetOnlyTrackers`), and so are the trackers of a torrent or link from such a device. Every
    announcement looks its name up again and checks every address and every redirect, on the engine's own connections; such trackers
    aren't scraped, and of the peers they name only those on the internet are tried. A link's peers (`x.pe`) and a peer from
    `torrent.addPeer` have to be addresses in numbers on the internet. The DHT nodes a torrent file names (`nodes`) are asked only
    where they're on the internet (`ResumeState.internetOnlyNodes`, DHTNode+Internet.swift): an address in numbers that isn't this
    device's own, or a name that isn't a local network's and whose addresses are all on the internet, which are then the ones asked;
    a name that a proxy looks up is left out. A
    torrent or link that the server has already keeps what it has: nothing from afar is merged into it.
  - Through a proxy of the person's, which looks names up itself, only its own network is reachable from there, which is left to it, as
    for web downloads. What a feed links to (`feed.download`) is the feed's, which only a device that manages adds, and which its rules
    would download too.
- A method that isn't in the table (`RemoteMethods.all`) is refused, so a method that's new in the bridge only becomes reachable
  from afar once it's added there, with its right and its paths.
- RemoteKit's own methods: `remote.devices` → [{id, name, system, app, rights, paired, lastUsed, isConnected, isThis}], never with a key;
  `remote.removeDevice` {id}; `remote.setRights` {id, rights}; `remote.leave` removes the device that calls it. `remote.invite`
  {rights, name?} → {link, code, expires} is the host's (`RemoteMethods.hosted`), offered only where `Configuration.methods` names
  it: by Swirl Server with its web page ("Signing in" below).

### Folders

The server has a list of folders that devices may name, such as its download folders. Every argument that's a path on the server
is checked before the engine sees it, and handed on as it was checked:

| Method | Paths |
| --- | --- |
| `torrent.inspect` | `path` |
| `torrent.add`, `torrent.addMagnet`, `media.add`, `feed.download` | `save.folder` |
| `web.add`, `web.addMetalink`, `web.addPage` | `save.folder` |
| `feed.rule.save` | `rule.action.place.folder` |
| `feed.opml.import` | `path` |
| `torrent.move` | `folder` |
| `torrent.create` | `path`, `output` |
| `cloud.upload` | every item of `files` |
| `category.save` | `category.place.folder`, `category.unfinishedFolder`, `category.afterwards.unpack.folder` |
| `category.replace` | the same in every item of `settings.categories` |
| `category.change`, `category.moveTransfers` | `change.folder`, `folder` |
| `sync.add` | `folder` |
| `backup.create`, `backup.open`, `blocklist.import` | `path` |
| `backup.restore`, `import.preview`, `import.run` | `to` of every item of `folders`, `fallbackFolder` (leave it out for none: `""` is no path) |
| `backup.export`, `import.detect`, `import.scan` | `folder` |
| `backup.repair` | every item of `torrentFolders` and `dataFolders` |
| `settings.set` | `downloadFolderPath`, `backupFolderPath`, `disk.unfinishedFolder`; in every item of `categories.categories`, `place.folder`, `unfinishedFolder` and `afterwards.unpack.folder`; in every item of `watchedFolders.folders`, `path` and `moveTo.path` |

A path has to be absolute, at most 4,096 bytes and without a NUL. `.` and `..` are taken out, the longest part of it that exists has
its links followed (`realpath`), and the result has to be one of the folders or inside one. A link that leads nowhere is refused,
since a new file would appear wherever it points. Without any folder in the list, no path is allowed, and the engine uses its own
places. Places in the cloud aren't paths on the server and aren't checked here.

### Playing from the server

`torrent.streamURL`, `media.playURL` and `cloud.playURL` give the engine's own addresses (`http://127.0.0.1:…`) or a file's path,
which only work on the server. For a device, `RemoteEngine` opens a **stream** in their place and answers with its link:

```json
{"url": "swirl-stream://<id>/Film%20One.mkv", "stream": {"id": "<id>", "name": "Film One.mkv", "type": "…"}, "type": "…"}
```

- `id` is 16 random bytes in hexadecimal, made for this one file and this one device: it's the stream's name and its secret.
  Another device's call with it is `notFound`, the same as an id that never existed.
- `stream.read` {id, offset, length, part} → {data (base64), offset, size, type}. At most 1 MB a piece (`length` is cut to it),
  at most two reads of a device at once (more are `busy`), and 30 seconds for each, since a torrent's piece may still have to
  arrive. `size` is the whole file's when the server knows it. Past the end, `data` is empty. Pieces aren't kept for `once`:
  they're large, and the player asks again anyway.
- `part` is only for a playlist (`application/vnd.apple.mpegurl`, or a name ending in `.m3u8`): another file next to it, one name
  of letters, digits and `-._~`, as the playlist names it. Anything else is `invalid`.
- `stream.close` {id} ends it. `cloud.stopPlaying` with the link does too, and lets go of the file on the server as the app does.
  A stream that isn't read for six hours ends by itself, a device has at most 32 and the server 256, and a removed device's end
  with it, as do those of a device whose rights drop below `control`, which `stream.read` needs.
- The server reads the engine's address with a range (`Range: bytes=…`), never takes in more than the piece, and answers only
  what the engine opened. A conversion's playlist and parts ("Converting while it plays", below) are read with the same `stream.read`. Swirl Server gives `RemoteEngine` the engine's own answer, so streams work the same there, and adds
  `playAddress`, the whole address of its streaming port with a secret for the file (`/play/<secret>/<name>`), when `[streaming]`
  listens and its `address` says where: for players that can't use this connection, such as a TV. A website's address, which the device can reach itself, is passed on as it is, and so is a path where
  there's no file, such as Swirl Server's own `/play/…` addresses.
- `RemoteClient.read(stream:…)` reads pieces; the app's player gets them from it.

### Converting while it plays

Where a device can't play a file as it is, or a smaller quality suits its line, the host converts it while it plays, as Swirl
Server's web page does with its `/play/…?convert=` address. Both kinds of host do. Swirl Server uses FFmpeg through Swirl's guard
(`RemoteConverting.swift`) while `[streaming] conversions` is above 0. The Mac's app and its background part use the media service's
FFmpeg in its sandbox (`ffmpeg.sb`, `MacConverter.swift`), as for the Mac's own player, with the Mac's H.264 encoder
(`PlaybackFit.swift`), at most two at once for all devices together. Either FFmpeg reads only the one address of the engine's on the
host that it's given, never a file: for converting, the engine gives out a finished video or song, which `media.playURL` otherwise
answers with its path, at an address with a secret of its own, as it does a file in the cloud (`forConverting`, the bridge's
`Engine+PlayingFiles.swift`), and lets go of it once the conversion ends.

- `stream.conversions` {} → {profiles}: the qualities the host converts to now, `1080p`, `720p`, `480p` and `audio` on Swirl
  Server and on a Mac, and none where it can't. Devices offer converting only where it names some, and say plainly when it names none.
- `torrent.streamURL`, `media.playURL` and `cloud.playURL` take `convert` (one of those names) and `start` (seconds into the film,
  moved into 0 to 172,800, two days). A name that isn't offered is `invalid` with `convert`, a start that isn't a number `invalid`
  with `start`. Without a converter, or for a video that still plays from its website because the host hasn't downloaded it yet,
  it's `cantConvert`, and while as many conversions run as the host allows (`[streaming] conversions` on Swirl Server, the web
  page's included; two on a Mac), `busy`. The engine gets the call without them and with `forConverting`, and both need what
  playing needs: `control`.
- The answer is a stream as above, a playlist that grows (HLS with MP4 parts, `EVENT`): `{"url": "swirl-stream://<id>/index.m3u8",
  "type": "application/vnd.apple.mpegurl", "stream": {…}, "conversion": {"profile", "start", "length"}}`, where `length` is the
  film's whole length in seconds when FFmpeg said it. The server answers once the first part is there, at most 150 seconds later.
- `stream.read` without `part` reads the playlist, and with `part` its beginning `init.mp4` and the parts `0.m4s`, `1.m4s`, … that
  it names. A part begins with a picture that starts on its own and lasts about four seconds, at most ten. The stream's time 0 is
  `start` in the film, which a player adds, and seeking outside what's converted calls the method again with another `start`: the
  device's earlier conversion of the same file ends first, so that it never takes a second place.
- Limits: FFmpeg converts at most eight parts ahead of the one read last and waits while nobody reads; at most 32 MB of parts are
  kept, the played ones letting go first (one asked for again is `notFound`, and the device starts again there); a device has at
  most two conversions and four reads of them at once; one that isn't read for two minutes ends, and a removed device's end at
  once, as do those of a device whose rights drop below `control`.
  `stream.close`, or `cloud.stopPlaying` with the link, ends it at once and frees its place. What FFmpeg writes is read box by box,
  each at most 32 MB, and what can't be read ends it (`ConvertedParts.swift`). On a Mac, FFmpeg first looks into the film for its
  tracks and length, at most 90 seconds (`tooSlow` after that, and that FFmpeg ends); what it writes into its pipe is read as it comes, and a read looks
  every quarter of a second whether the conversion was stopped, so that a stopped one never waits for FFmpeg (`PipedConversion.swift`);
  and a Mac that stops answering devices ends every conversion.

### States and events

States are the bridge's events whose latest value is all that counts: `update`, `media`, `uploads`, `feeds`, `feedRules`, `cloud`, `settings`,
`categories`, `unfinished`, `sync`, `web`, and the server's own pages: `route`, `backups`, `watchedFolders`. The route and the backups say
whether a password is saved as `hasPassword` and `hasAutomaticPassword`, and also as `savedLogin`, `loginUnreadable` and
`automaticCopiesEncrypted`, which earlier servers sent alone, since they took out the flags named like a password as well.
While Swirl Server starts an engine again after a restore, its `backups` state also has `restarting` true, until the new engine's own comes.
Events happen once: `completed`, `failed`, `metadata`, `mediaCompleted`, `mediaFailed`, `webCompleted`, `webFailed`, `uploadsFinished`, `problem`, `creating`.
`uploadsFinished` {count, name} says that nothing is left to send to the cloud; the apps show it as they do for their own uploads, with the
server's name ("Upload Complete": "Holiday.mov on “NAS”"), and the web page as a message.
(`reveal` opens a folder on the device itself, and `webNotify` and `webAutomation` are what a category does on the server itself once a web
download is done: they aren't sent.) The contents are those of `Docs/MOBILE.md`.

- `watch` starts them. Each state comes whole first (`state`, with its `seq`), and then as `change`: a merge patch (RFC 7396) that
  turns the state of `base` into that of `seq`. A device applies a change only to the state `base`, and otherwise sends `resync`
  for the topic and gets it whole again.
- A patch can't set a member to null, so states have no nulls in their objects: as in the bridge, what's missing is left out.
- **Lists of things with an id travel as objects by that id**, so a patch only carries what changed: `[{"id":"a",…},{"id":"b",…}]`
  is sent as `{"@items":{"a":{…},"b":{…}},"@order":["a","b"]}`. A list in which not every item has an id of its own stays a list.
  `RemoteConnection` turns them back, so the app gets the bridge's form.

| Topic | Lists by id |
| --- | --- |
| `update` | `torrents` by `id`, `labels` by `name`, `trackers` by `host` |
| `media`, `uploads` | `items` by `id` |
| `feeds` | `feeds` by `id`, and each list in `items` by `id` |
| `feedRules` | `rules`, `history` and `waiting` by `id` |
| `cloud` | `accounts` by `id` |
| `settings` | none |
| `categories` | `settings.categories`, `settings.rules` and `batches` by `id` |
| `unfinished` | the `uploads` of every connection in `accounts` by `id` |
| `sync` | `pairs` by `id` |
| `web` | `downloads` by `id` |

- A device that doesn't take what it gets (more than 1 MB not yet taken) gets no changes for a while, and then one patch with all of
  them. Above 8 MB, the connection ends with `limits`.
- One device leaving out states it doesn't want costs the server nothing: the patch is made once and sent to all that are up to date.

### Staying connected

Devices send `ping` every 30 seconds. The server ends a connection without any message for 90 seconds; a device ends one after
75 seconds. `RemoteClient` connects again after 1, 2, 4 … up to 60 seconds, and stops trying when the device was removed, the
server's key changed, or there's no version in common. It keeps the last value of each state, so the app can show it at once, as
older, while it connects.

## Pairing

The person opens pairing on the server, and chooses what the new device may do. That makes one QR code and one typed code, which
work for five minutes and only once: the first device that pairs uses both up. Opening pairing again makes new ones.

### By QR code

```
swirl://pair?v=1&k=<server key>&s=<secret>&a=192.168.1.5%3A7443&a=…&b=<Bonjour name>&n=<server name>&e=<expiry, Unix seconds>
```

`k` is the 32-byte SHA-256 of the server's SubjectPublicKeyInfo and `s` a 16-byte random secret, both base64 for addresses without
`=`. There are up to 8 addresses `a`, IPv4 first, and at least one address or the Bonjour name. They're the same as the welcome's:
the addresses from outside first, then this device's own that its reach lets connect, and on a server whose listener is bound to
some addresses only, such as Swirl Server with `[remote] listen` (`RemoteServer.Configuration.listening`), only those, each with
its own port. Everything but letters, digits and
`-._~` is escaped. A link longer than 2,048 bytes, with more than 32 parts, with another scheme, host or version, or with keys of
other lengths, is refused. The scheme `swirl` is the apps', so the system camera opens Swirl with it.

1. The device connects to the addresses one by one, and to the Bonjour name last, and accepts only the key `k`.
2. It sends `hello` with `intent` "pair". The server answers `welcome` with `pairing`.
3. It sends `pair` with `method` "secret" and
   `proof = HMAC-SHA256(key: secret, message: lv_cat("SwirlQR1", device key, server key, binding))`, where `lv_cat` writes each part
   with its length in LEB128 in front, as CPace does.
4. The server compares the proof in constant time and answers `paired`. The connection is the device's from then on, and the
   device keeps the server's key, name and addresses (`PairedServer`).

A wrong proof is `bye` `pairing`. After the five minutes it's `expired`, and once the code was used, `used`.

### By typed code

For a device without a camera, such as a Mac that pairs with a Linux server, the server shows eight digits ("1234 5678"). The device
connects to an address that the person typed or that Bonjour found, without knowing the server's key, and the two run
**CPace** (draft-irtf-cfrg-cpace-21) with X25519 and SHA-512:

- `PRS` = the eight ASCII digits. Spaces and dashes in what was typed are left out, and digits of every script count.
- `CI` = `lv_cat("SwirlCode1", device key, server key)` with the keys as each side saw them in TLS. `sid` = the binding.
  `ADa` = `ADb` = empty. The order is fixed: the device starts (`transcript_ir`).
- The generator is Elligator 2 (RFC 9380, section 6.7.1, Z = 2) of the first 32 bytes of the SHA-512 of the generator string,
  with bit 255 cleared. X25519 comes from CryptoKit, or swift-crypto on Android and Linux. Before it's used, a received point has
  bit 255 cleared and is reduced modulo p, and a result of all zeros ends the run.
- `ISK = SHA-512(lv_cat("CPace255_ISK", sid, K) ‖ transcript_ir(Ya, "", Yb, ""))`.
- Confirmation: `Kb = HKDF-SHA256(ISK, salt: empty, info: "Swirl pairing server", 32)` and `Ka` with "Swirl pairing client";
  `Tb = HMAC-SHA256(Kb, transcript)`, `Ta = HMAC-SHA256(Ka, transcript)`.

Messages: the device sends `pair` with `method` "code" and `share` (Ya); the server answers `pairStep` with its `share` (Yb) and
`confirm` (Tb); the device checks Tb, and only then sends `pairConfirm` with Ta; the server checks it and answers `paired`.

Someone in between would have keys of their own and another TLS connection, so the two sides would have different `CI` and
`sid`, and different keys. Someone who doesn't know the code can test one guess for each try, and never more at home: that's what
CPace was made for. **Each share counts as a try**, whether or not it's confirmed; after three, the code doesn't work any more, and
each failed try makes its address wait longer.

Why CPace: it's a balanced PAKE for exactly this, short codes between two sides that are both online; it needs nothing but X25519
and SHA-512, which CryptoKit and swift-crypto both have; and the only part of its own, Elligator 2, is small and checked against the
draft's test vectors. SPAKE2 would need fixed points and point arithmetic that CryptoKit doesn't offer, and OPAQUE is for passwords
that a server keeps, which needs registration first.

### What both keep

The server keeps each device as `RemoteDevice` (id, name, system, app, the SHA-256 of its key, rights, when it was paired, when
it was last used) in a file of its own (`RemoteDeviceFile`, `{"version":1,"devices":[…]}`), readable only by the user. A file that
can't be read is put aside as `….unreadable` and a new one begins; one that a newer version wrote is left as it is, and nothing
is saved over it. A device that pairs again keeps its id. The device keeps `PairedServer` (the server's key, name, version, where it
was reached, its own id and rights there), which the app saves.

## Devices

The server lists the paired devices with when they were last used. The person can rename them, change their rights, and
remove them. **A removed device's connections end at once**, with `bye` `removed`, and its key no longer gets through TLS. A
device can also remove itself (`remote.leave`), and managers can do all of it from afar.

## Who can connect

The server checks the address of every connection before TLS starts, and again when it's handed over:

| Setting | Who |
| --- | --- |
| Home network (`homeNetwork`), the start | 10/8, 172.16/12, 192.168/16, 169.254/16, 127/8; IPv6 loopback, link-local (fe80::/10), unique local (fc00::/7); IPv6 addresses in the same network as one of the server's (the first 64 bits, or more as the interface says) |
| Home network and VPN (`homeAndVPN`) | also Tailscale: 100.64.0.0/10 and fd7a:115c:a1e0::/48 |
| Anywhere (`anywhere`) | every address, such as through a forwarded port; the app warns before |

IPv4 addresses in IPv6 form (`::ffff:a.b.c.d`) count as IPv4. For IPv4 only private addresses count, so a server in a data centre
with a public address doesn't take its neighbours there for its home network. From outside, in this order:

1. **A VPN of the person's own, or Tailscale.** Recommended and explained in the app: nothing is open to the internet, and Tailscale
   gives every device an address that only the person's devices can reach.
2. **The forwarded port**, with `anywhere`. The app says that the port is then reachable by everyone, and that only pairing
   and the keys protect it.
3. **A relay** that only sees encrypted data (below). Running one is the owner's decision.

## Against attacks

- **Limits and times** (`RemoteLimits`): 32 connections, 4 per device, 8 that aren't known yet and 2 of those from one address;
  `hello` within 10 seconds, each step of pairing within 60; the message sizes, calls and bytes above.
- **Growing waits**: every failed try from an address (a handshake that failed, an unknown device, a wrong secret or code, a
  message that can't be read) makes the next connection from there wait 1, 2, 4 … seconds, at most 15 minutes. An hour without
  failures forgets them, and the list has at most 4,096 addresses.
- **Replay**: TLS without resumption or early data; proofs and CPace bound to the binding of their connection; call ids that only
  go up; `once` keys. A recorded connection, played again, fails at TLS, and a recorded pairing fails at its proof
  (`refusesARecordedPairing`).
- **Websites in the browser**: a page that someone has open can make the browser connect to addresses in the home network. It gets
  nowhere here: the server wants a client certificate and the protocol name `swirl-remote`, which browsers don't have. The web page
  that the server will offer follows `WebGuard`: the Host header has to name the server itself, which DNS rebinding can't
  change; whatever changes something has to come with the server's own Origin and `Sec-Fetch-Site: same-origin`; preflight requests
  are refused, so no other website ever gets permission (there's no Access-Control-Allow-Origin, and no Private Network Access);
  and every answer forbids frames, guessing of types, referrers and caches. Signing in there is by passkey, or a password with a
  second factor.
- **No passwords** in anything that leaves the server, and **no paths** outside the allowed folders (above).
- **Text from devices** (names, systems) is cut to 64 characters and has no control or direction characters, which could make one
  name look like another.
- **No logs** of names, addresses or keys.

## Finding servers

A server announces itself in the home network with Bonjour: the service type `_swirl._tcp`, its name, and a TXT record with `v`
(the versions it speaks, such as `1`) and `id` (the first 16 hexadecimal digits of its key's SHA-256). Anyone can announce anything,
so `id` is only a hint for which paired server it may be; the connection checks the whole key.

- **Apple**: `RemoteListener` announces with `NWListener.Service`, and `RemoteBrowser` finds with `NWBrowser`. The apps' Info.plist
  names `_swirl._tcp` in `NSBonjourServices`; iOS asks for the local network permission (`NSLocalNetworkUsageDescription`). Both
  go the route's way for remote control ("Apple (built)" below): the browser looks on every network while it's direct and only
  on the route's interface while it's bound, and the Mac announces itself only while it's direct.
- **Android**: `NsdManager` with the same service type, and the local network permission on Android 17. It looks only where the
  route lets remote control go ("Android (built)" below).
- **Linux**: Swirl Server answers by itself, with a small Multicast DNS responder (`ServiceAnnouncer`, `MulticastDNS.swift`): it
  probes for its names, announces them twice, answers questions for `_swirl._tcp.local`, its instance, its host
  `swirl-<8 hexadecimal digits of the key>.local` and the list of service types, defends them, takes "Name (2)" when another
  server has the name, and says goodbye when it stops. It speaks only on interfaces with an address of a home network (10/8,
  172.16/12, 192.168/16, 169.254/16), answers only senders on the same link, gives the addresses of the interface that asked, sends
  the same answer at most once a second, and reads every packet with the limits of `DNS.parse` (9,000 bytes, 256 records, names of
  at most 255 bytes, compression only backwards). Whatever the question, an answer stays within what RFC 6762 allows: a plain
  resolver's, which repeats every question it asked, has at most 512 bytes or isn't sent, and the others stay within 9,000 bytes
  with their headers; records that don't fit are left out, the additional ones first. Avahi's D-Bus interface was the other
  choice: it needs D-Bus and a daemon, which containers and small servers rarely have, and a client library of its own; with
  Avahi on the same computer, both answer, each for its own names, as RFC 6762 allows.

## How each system builds it

### Apple (built)

`TLSParameters` makes the options for both sides: `sec_protocol_options_set_min_tls_protocol_version(.TLSv13)`, the local identity
(`sec_identity_create`), `sec_protocol_options_set_peer_authentication_required(true)`, resumption and tickets off, the protocol name,
and a verify block that only computes the fingerprint of the first certificate and asks whether it's acceptable. After the handshake,
`sec_protocol_metadata_access_peer_certificate_chain` gives the other side's key, and `sec_protocol_metadata_create_secret` the
binding. `TLSConnector` opens connections for devices, `RemoteListener` listens for the server, and `TLSLink` carries the bytes.

**The way there** is `remoteControl`'s in the route (`RemoteRoute.swift`), which all three ask before they start: RemoteKit
depends on NetworkRoute, as every module that connects does, and takes `NetworkRouter.shared` and `LocalRelay.shared` unless it's
given others, so a process that never configures them, such as the command line `swirl`, goes straight there.

- `TLSConnector` waits up to 15 seconds for the way, and then reads as `unreachable` with the route's reason; the client tries
  again after its usual waits. It goes straight there, bound to the route's interface (`requiredInterface`, names looked up there
  too), or through Swirl's relay with HTTP's `CONNECT` (a privacy context with the relay as its only proxy, no failing over),
  which takes the proxy's way and looks the name up there. A server found nearby (`.service`) has no address that a proxy could
  reach, so it's refused through the proxy. An exception of the route, such as the home network, counts for the address.
- `RemoteListener` listens on every network while the way is direct and only on the route's interface while it's bound, and isn't
  announced then. Through the proxy, which can't carry connections from others, while the way waits and while it's off, `start`
  throws the route's `RouteError` and the Mac shows why (`RemoteControl.Status.waiting`).
- `RemoteBrowser` looks as in "Finding servers", and says why it doesn't (`RemoteBrowser.Hold`), below "Found in Your Network".
- Every connection, both sides, keeps a `RouteWatch` from before it starts: once the way changes, such as when the VPN goes away,
  it's cancelled at once, and so are the listener and the search. The Mac listens again the new way (`RemoteListener.isCurrent`),
  and devices connect again with their usual waits.

`RemoteIdentity` keeps the key in the keychain: made with `SecKeyCreateRandomKey` as a permanent P-256 key, in the Secure Enclave
where there is one, readable after the first unlock and only on this device; the certificate is added next to it, and the keychain
makes them an identity. Where the data protection keychain isn't allowed, the key is in software in that keychain, and on a Mac
without the entitlement for it, in the user's keychain file.

**The device's side on the Mac, iPhone and iPad** (transfers so far). `RemoteModel` (`Packages/TorrentKit/Sources/RemoteModel`)
is a paired server's engine as the apps use it instead of their own, and `App/Model/RemoteServers.swift` follows it on the main actor:

- `ServerSession` keeps one server connected with `RemoteClient`, and reads `update` and `torrent.details` into the engine's own
  types (`RemoteDecoding`, the shapes of `JSON.torrent`, `JSON.statistics` and `JSON.details`). Every member is checked for its kind,
  and lists for their length (at most 100,000 transfers, a million files, 10,000 peers); a transfer that can't be read is left out
  and doesn't take the others with it, a state a newer server has is shown as stopped, members it doesn't know are left alone, and
  a path on the server never becomes a file here (`contentURL` is nil). Only what the transfer screens show is read of the
  statistics; the settings pages read the rest themselves.
- **Own changes at once.** Pausing, resuming, stopping, starting now, checking, removing, labels, priority, order, the queue,
  names, limits and seeding goals show before the server answers (`PendingChanges`). A refusal takes the change back at once and
  says why; a yes keeps it until the server's state shows it too, or for 5 seconds; one without an answer goes after 2 minutes.
- **Nothing twice.** Each call has its own `once` key for all its tries: `RemoteClient` sends it again after a lost connection, and
  `ServerSession` once more after waiting in vain for one, and the server answers from the first time (`RemoteClient.call(_:_:once:)`).
  What the rights don't allow, or devices may never call from afar, isn't sent at all.
- **The last known state at once.** The states of the server that's shown are kept in a file of their own on the device
  (`StateCache`, `Remote Servers/<key>.json` in the app's folder, at most every 20 seconds and when it stops; one that a newer version
  wrote is left as it is), shown at the next start
  before the server answers, with "Shown as it was 5 minutes ago." until it does. Other paired servers only stay connected to say
  whether they can be reached and with what rights; on iPhone and iPad every connection ends while Swirl isn't on screen.
- **The switch** is at the top of the Mac's sidebar, at the top of the Transfers tab and in the iPad's sidebar: this device and
  every paired server, with its state (connected, can't be reached, removed this device, key changed, needs another version) and
  rights. While a server is shown, the transfer list, cards, menus, details and adding all go there (`TorrentStore+Remote.swift`);
  what only works on the device itself, such as showing files in the Finder or playing, says that the files are on the server.
  The Mac's sidebar shows the server's transfers, labels, trackers and categories, and its feeds, downloads and connections (below).
- **Everything else of the server** (`App/Model/ServerMirror.swift`). While a server is shown, the screens get copies of this
  device's own stores, which keep nothing here (their files are in a folder of their own that's emptied first, their settings
  in a domain of their own) and never start their own work: `FeedStore` and `FeedRuleStore` from `feeds` and `feedRules`,
  `MediaStore` from `media`, `CloudStore` from `cloud` and `CloudUploads` from `uploads`, read by `RemoteStates`
  (`RemoteModel/ServerStates.swift`) in the app's own Codable forms, each list checked for its length and an item that can't be
  read left out. Every action of those stores goes to the server as the bridge's method (`feed.*`, `feed.rule.*`, `media.*`,
  `cloud.list`, `cloud.createFolder`, `cloud.delete`, `cloud.remove`, `cloud.retryUpload`, `cloud.cancelUpload`), shows at once
  and is taken back when refused, as for transfers. The feed screens of the Mac, iPhone and iPad offer only what the device's
  rights allow (`FeedStore.canChange` for feeds, rules, logins and history with `manage`, `canMark` for marking and refreshing
  with `control`, `canDownload` for items with `add`), and say when the feeds and rules may only be looked at. A server's connection is a `ServerDrive`: listing, folders, deleting and
  playing go there, and its credentials never leave the server; what the bridge's `JSON.account` sends is checked once more
  for anything that signs in. Renaming, moving, copying, links, searching inside folders and the free space go there too
  (`ServerMirror+Cloud.swift`: `cloud.rename`, `move`, `copy`, `share`, `search` and `space`), with the arguments the bridge
  reads and its answers checked (items no more than a search finds or a move moved, links only to web addresses, the free space
  as numbers that this device puts in its own words). What a connection's service can do comes from `cloud.capabilities`, asked
  once for each connection while the server is shown, and the browser offers only that, and only what the rights allow:
  searching and the free space with `control`, renaming, moving, copying and links with `manage`. A copy, also to another of the
  server's connections, goes through the server where the service can't copy by itself, and is in the server's list of uploads.
  What arrived there is compared and cleared there too (`uploads.compare`, for a file whose `canCompare` the server sets, and
  `uploads.clear`, with `control`), and the page that turns on seeding from the cloud shows the server's own estimate
  (`cloudSeeding.estimate`, read strictly by `ServerMirror.estimate`).
  Not from afar, and said so: adding or changing a connection (the server keeps its passwords),
  uploading this device's files to it, importing feed rules (`feed.rule.import` is never taken), and
  showing a server's file in the Finder or Files.
- **Categories, unfinished uploads and folders kept in step** (`App/Model/ServerMirror+Lists.swift`), in the same way: a copy of
  `CategoryStore` from `categories` (the categories with their rules, how many transfers each has, and the batches that change
  many at once), the copy's `UnfinishedUploadList` from `unfinished` and a copy of `CloudSync` from `sync`, read by
  `RemoteModel/ServerLists.swift` with the same checks. Their actions are `category.*`, `unfinished.remember`, `look`, `remove`
  and `removeSwirls`, and `sync.add`, `update`, `remove`, `preview`, `run` and `cancel`, shown at once and taken back when refused;
  a batch shows its progress as the server's state has it. A folder there (a category's place, its unfinished folder, where it
  unpacks, a folder kept in step, where transfers move) is typed, since this device can't browse the server, and the server
  only takes those it allows ("Folders"). Changing categories needs `manage`, and a device that may only look says so; a server
  without the `categories` state shows the categories of its settings, and says that its version can't change them from afar.
  A plan of a server's sync comes with the first 300 steps of each kind and how many there are (`SyncPlanTotals`).
- **Web downloads** (`App/Model/ServerMirror+Web.swift`), in a copy of `WebDownloadStore` from `web`, read by
  `RemoteModel/ServerWebDownloads.swift` with the same checks, which Downloads, the Mac's sidebar and the iPhone's tab show beside the
  server's video and audio. What a link is, the server decides (`web.inspect`), and every action is its `web.*` method, shown at once
  and taken back when refused: adding a link, a list or a numbered series, a Metalink file and a page's files by kind, with the server's
  download folder, a folder there that's typed, one of its connections, and its categories; pausing, going on, trying again and starting
  over, the queue, speed limits, checksums, mirrors and sign-ins, which the server keeps in its encrypted store. A page whose files wait
  to be chosen is read there (`web.pageLinks`) and offered on this device, since the server's own offer is its own screen's, and its
  files are added with `web.addPage`. The server's words for checks, warnings and reasons are shown as they are; a file on the server
  can't be opened or shown here, which the screens say, and one in the cloud is shown among the server's connections. A typed address
  goes as `typed` only with `manage`, and nobody is asked for a folder of this device's. What finishes or stops there is a notification
  (`webCompleted`, `webFailed`). A server without the `web` state has an older version, and says so when something is tried.
- **Paired devices.** A device that manages a server lists the others there (`remote.devices`: name, system, app, rights, when
  each was last used and whether it's connected, never a key), changes their rights, and removes one, which goes from the list at
  once and whose connections the server ends at once (`ServerDevices.swift` on the Mac, iPhone and iPad).
- **Settings**: the server's own (`RemoteSettings`: everything but how the device looks, locks, tells and adds, its keep-awake
  and work in the background, and whether its library goes into the system's backups) in a copy of `AppSettings`
  (`AppSettings+Server.swift`), which the Downloads, Queue, Bandwidth, Connection, Privacy, Advanced and Backup pages show while a
  server is. While a server is shown the app shows that server, so its queue (time plans with their conditions, slow transfers
  and the order of seeds), route, watched folders and automatic backups are its own there; this device's own stay as they were,
  and this device's own route, which also takes remote control to the server, is changed while this device is shown. What stays
  this device's is kept in step both ways, so the same pages still show it. A change goes as one `settings.set` with what differs, a moment after the
  last one, and goes back when the server refuses; a device without `manage` only looks. The statistics' parts about the whole
  server (port forwarding, uTP, holepunching, blocklists, the route, reachability) are read too, with the server's words.
  The categories are the server's too, with their own state and methods (above), so that two devices don't save over each other.
- **The server's own pages** on the Mac, iPhone and iPad (`ServerMirror+Pages.swift`, and the views in
  `App/Views/Remote/ServerPageParts.swift`, `ServerRoutePage.swift`, `ServerConditionsPage.swift`, `ServerWatchedFoldersPage.swift`
  and `ServerBackupPage.swift`, which both apps compile): RemoteModel reads the states `route`, `backups` and `watchedFolders`
  (`ServerPages.swift`, with limits and tests with damaged input) and what `ban.list`, `history.get`, `diagnostics.report`, the
  backups' and the moving in's methods answer. Each page says whose it is, and offers, disables with the reason or leaves out
  each control by the rights. Time plans, the queue's rules and the conditions are the server's `queue`, with what holds its
  transfers back now and its plans' next change from its statistics, by its clock. The route shows the server's ways, VPN, proxy
  and exceptions; an interface, the VPN and an exception the server reads itself go by `route.useInterface`, `route.pickVPN` and
  `route.addException`, the proxy by `route.setProxy`, whose password is sent once and never shown, only whether one is saved
  (`savedLogin`), and the Test runs there. Watched folders are paths on the server, typed or picked among the folders it's known to
  let other devices name (its download folder, its categories' and watched folders; a device can't list its folders), with what
  each did. Backups are made there with a password, always; automatic copies are listed and opened by name; restoring reads the
  backup first, maps its folders to the server's and says what it replaces before it asks once more; moving in reads another app's
  list in a folder there; exporting and repairing work on its library, and a repair also reads the torrent files of a folder there,
  typed or picked the same way. Bans are listed when the count changes, added from a peer's
  menu with `control` and lifted with `manage`. The history is the server's, and an export of it is made on the device with
  `HistoryEntry.file`. The diagnostics report is the server's own, without addresses and paths, which the device takes out once more.
  "Try Again" for port forwarding and "Check from Outside" on the Connection page ask the server's router and about the server
  (`portMapping.retry`, `reachability.check`, with `manage`); RemoteModel reads the check's state from the server's
  `statistics.reachability.check`, and a server from before that sends none keeps the check to its own pages.
  What can't be done from afar says so: importing a blocklist file of this device, and asking the server to look into its watched
  folders now, which it does by itself.
- **Playing.** `torrent.streamURL`, `media.playURL` and `cloud.playURL` open a stream there, which `ServerStream` reads in pieces
  of at most 1 MB with `stream.read`, and `CloudPlayback` serves to the player at a random address on 127.0.0.1, with ranges, so
  seeking works. A playlist of parts, such as a video that the server still converts, is served by
  `CloudPlayback.address(forPlaylist:from:)` (`CloudPlayback+Playlists.swift`): the playlist is read anew each time the player asks,
  since it grows, and each part it names next to itself is read with `stream.read`'s `part`, with ranges; a part that isn't there
  yet answers 503, and the player asks again. Closing the player closes the stream there: `ServerMirror` keeps a file's stream by
  the address it gave the player, since `CloudPlayback` only closes a playlist's by itself, and a stream that nothing gets to play
  is closed at once. A cloud file is read through a `ServerDrive` of its own, whose streams close once its player lets go of it.
  Converting there ("Converting while it plays"): `ServerConversion` (`ServerMirror+Converting.swift`) asks `stream.conversions`
  once for each player, which offers the qualities where the device can't play a file as it is, and in its menu for a slower line
  (the Mac: `ServerConvertedPlayer.swift`; iPhone and iPad: `PlayerModel`). The converted playlist shows the film's own time from
  its `start`, and seeking outside what's converted asks the server again from there.
  When the server stops being shown, its players close, since their files leave the screens, and what `playback` gave ends with
  the copies, here and there, also where a player can no longer reach them.
- **Notifications.** Paired servers that aren't shown watch only the one-time events, so what finishes or stops on any of them
  is a notification while Swirl runs (`ServerNotice`), with the device's own choices for notifications. While Swirl is closed,
  iOS only allows pushes through Apple's service from the publisher: `RemotePush` (iOS) takes a push that only names the server,
  asks that server, and tells of what finished since the kept state; it's behind `SWIRL_REMOTE_PUSH`, off, and needs the
  `aps-environment` entitlement and the owner's push service.
- **Widgets, controls, Shortcuts, the Live Activity and the Share sheet** (`App/Model/ServerWidgets.swift`, `Shared/ServerIntents.swift`,
  `Shared/SharedServers.swift`). Each widget and control is set to what Swirl shows, this device, or a paired server
  (`TransfersSourceIntent`, `ControlSourceIntent`); the Shortcuts take the same choice. Extensions never hold this device's key: the
  app writes the paired servers with their names and rights only (`Servers.json` in the shared folder), and each server's summary
  (`Servers/<key>.json`), current for the server that's shown while the app's connection is, and otherwise kept with the time it was
  known, which the widgets show as "As of …"; nothing else is watched, since that would cost data nobody asked to spend. A server
  that isn't paired any more leaves the widgets with everything known of it, and a widget set to it says so. A device that may only
  look gets no buttons that change anything, and its controls are turned off; the speed limits, which are a server's settings, need
  `manage`, and their control says "Not Allowed" without it. What a widget,
  control or Shortcut asks of a server is done by the app with its connection: in its own process for Shortcuts and, on the iPhone and
  iPad, for every widget button and control (`LiveActivityIntent`); from the Mac's widget extension through `ServerOrders.json` and a
  Darwin notification while the app runs. While it doesn't, the Mac's widgets show "Open Swirl to control this server" in place of
  their buttons, and a control answers "Open Swirl to control …". An order waits half a minute for its
  answer and goes once whatever happens to the connection; on an iPhone whose connections ended, it opens one of its own for it, and
  the summary it finds afterwards goes to the widgets. Commands for this device stay this device's while a server is shown
  (`pauseAllHere`). The Live Activity follows the shown server's transfers while the app's connection is current; once it isn't,
  this device's own take their place, or it ends saying "Open Swirl to follow … again", since iOS ends every connection while Swirl
  isn't on screen; the Mac's draws nothing of a server it can't reach. The Share sheet asks where torrents and magnet links go when
  there are servers that let this device add, leaving out those that ended the pairing (they removed this device, changed their key
  or need another version: `takesShared`), and hands them to the app with that choice (`SharedInbox.Parcel`), which adds them
  there with the server's folders and categories; videos, songs and web addresses stay on this device, and the sheet says so.
- **Pairing**: the iPhone's and iPad's camera reads the QR code (`NSCameraUsageDescription`), or the system camera opens its
  `swirl://pair` link; the eight-digit code goes to a server that Bonjour found or whose address was typed; the Mac pastes the
  link or types the code. `PairedServer` is kept in the settings (`remoteServers`, with the one that's shown in
  `remoteShownServer`); a list that a newer version wrote is left as it is. A server that removed this device shows Pair Again.
- **Adding** on the server sends a torrent file as base64 through `torrent.inspect` and adds it with the token (at most 3 MB, since
  a message after pairing is at most 4 MB), and magnet links through `torrent.addMagnet`, with the server's download folder, its
  categories (`category.list`, a `look` right), a folder that the server allows, or a folder in one of its cloud connections
  (`cloud.accounts`, a `look` right), which is browsed there and so needs `control`; without it the sheet says so, and so do the
  places of video and audio and of web downloads. Files and links that other apps share go to the
  server that's shown, and the sheets for adding on this device can hand them to a server instead ("Add On"). A feed item, and a
  transfer handed over with Send To, goes where the server puts new transfers, which can be one of its connections.
- **Send To** in a transfer's menus hands it to another paired server, or back to this device: the torrent file with its
  trackers where this device has it, otherwise the magnet link, with whether it runs, its labels, priority, order and skipped files.
  The data comes from the swarm, in which the one that has it is a peer too. One that this device sends and that runs here stays
  this device's peer for the server until it has the data: with `control` there, `torrent.addPeer` names this device at its address
  next to the server's (`OwnPeer.address`), while it listens and the route lets peers come to it, and the transfer is forced here, past
  the queue and its seeding goals, until the server's `completed` for it, a week, or the server's removal (`SendHolds`, kept in the
  settings as `sendHolds`); then it goes back to the queue, unless the person paused it since. One the person forced, or one the
  server had already, isn't held.

### Android (built)

Android only connects to servers. Kotlin speaks the whole language itself (`engine/remote`), and only CPace's arithmetic comes from
RemoteKit, through the bridge, so that it exists once.

- The key: `KeyPairGenerator.getInstance("EC", "AndroidKeyStore")` with `KeyGenParameterSpec` for P-256 and `PURPOSE_SIGN`, digests
  none and SHA-256 (TLS hands the key what it signs already hashed, as `NONEwithECDSA`), `setCertificateSubject(X500Principal("CN=Swirl"))`,
  valid from a day before until the end of 9999; the Keystore makes a self-signed certificate for it, which is all that's needed. Its
  fingerprint is the SHA-256 of `certificate.publicKey.encoded`, which is the SubjectPublicKeyInfo (`DeviceKey`, `Keys.kt`).
- TLS: `SSLContext.getInstance("TLSv1.3")` with a `KeyManager` for that key and `PinnedTrust`, an `X509ExtendedTrustManager` that takes
  only P-256 keys and compares the fingerprint of `chain[0].publicKey.encoded` with the paired one in constant time (or takes any P-256
  key for pairing by code); `SSLParameters.protocols = ["TLSv1.3"]`, `applicationProtocols = ["swirl-remote"]`, no name check, no session
  tickets, and a check of `socket.applicationProtocol` and of the protocol after the handshake; a new context for each connection, so
  nothing is resumed (`TlsLink`, `Link.kt`). Android 10 (API 29, Swirl's minimum) has all of it except the exporter.
- The way there is `remoteControl`'s in the route, which `RouteNetwork` says: straight there, on the chosen network only (its
  `socketFactory`, and names looked up there too), through Swirl's relay with HTTP's `CONNECT`, or not at all, which reads as
  "unreachable" with the route's reason.
- The binding: `android.net.ssl.SSLSockets.exportKeyingMaterial(socket, "EXPORTER-Swirl-Remote", null, 32)`, which Android has **from
  version 12 (API 31) on**. In TLS 1.3 no context and an empty one are the same. Only pairing needs it: Android 10 and 11 can't pair,
  and say so on the pairing page.
- A device that the server turned away is told in TLS 1.3 after its handshake ended, on the first read: Android calls that
  `refusedByServer` and keeps trying with the growing waits, since the person can see why on the server's page.
- Frames, the strict JSON reader (`StrictJson`: valid UTF-8, no name twice, 32 deep, numbers of 40 characters), merge patches and the
  lists by id are Kotlin's own (`Wire.kt`, `MergePatch.kt`), and so are calls with ids and `once` keys, `watch`, `resync` after a gap,
  `ping` every 30 seconds and the end after 75 silent ones (`RemoteConnection`), and connecting again after 1, 2, 4 … 60 seconds,
  stopping when the device was removed, the key changed or there's no version in common (`RemoteClient`).
- Pairing by QR code: Android's own camera (and Google Lens) read the code and open Swirl with the `swirl://pair` link, which
  `MainActivity` takes; the link can also be pasted. There's no camera of Swirl's own: a QR decoder would be a new dependency whose
  checksums only Gradle can write into `verification-metadata.xml`. The proof is HMAC-SHA256 in Kotlin.
- Pairing by code: the bridge's `pairingCode.start` {code, client, server, session} → {id, share}, `pairingCode.finish` {id, share,
  confirm} → {confirm} and `pairingCode.cancel` {id} run `CodePairingClient` (RemoteKit), which keeps the secret scalar. A wrong code is
  `wrongCode`, and nothing more is sent then.
- Bonjour: `NsdManager` with `_swirl._tcp`, only while the pairing page is open or a server has to be found by its name (`ServerFinder`).
  It goes `remoteControl`'s way, which it asks before it looks and again whenever `RouteNetwork.changes` says something new or the
  engine starts or stops: on every network while the way is direct; only on the route's network while it's bound, from Android 13 on
  (`discoverServices` with a `Network` and an `Executor`, and nothing that `NsdServiceInfo.network` places on another network); and not
  at all through the proxy, which can't carry multicast DNS, while the way waits or is off, or on Android 10 to 12 while it's bound.
  Then the search stops, what it found is forgotten, finding a server by name gives up at once, and the pairing page says why below
  "Found Nearby". The address can still be typed.
- The app: `RemoteEngine` implements the same interface as the engine on the phone, and `EngineSwitch` sends each call to this phone or
  to the server that's shown, so no store changed: transfers, video and audio, web downloads, feeds, uploads, the cloud, categories,
  unfinished uploads, folders kept in step and streams go there (`RemoteRights.isServed`), and the states `update`, `media`, `uploads`,
  `feeds`, `feedRules`, `cloud`, `categories`, `unfinished`, `sync`, `web`, `backups` and `watchedFolders` come from there. So do the server's
  own pages: its time plans and conditions (`queue`), watched folders, categories, blocklists and bans, extra trackers, automatic
  backups and moving in, history, diagnostics, port forwarding, the check from outside and its route are the server's while it's shown,
  with the methods of "Rights" above; its `route`, `backups` and `watchedFolders` states are read strictly before a page shows them
  (`ServerPages.kt`), without the server's network handles. Settings that are about the phone itself (how it looks, locks, tells and stays
  awake) stay the phone's, and so does its route, which its own connections follow, the one to the server too: the server's route shows on
  the Privacy page from its own settings and `route` state (`RemoteControl.serverRoute`), with a line on where the phone's is changed, and
  the server's own route setting is changed with `settings.set` there (`EngineSwitch.setThere`). The page of the phone's network and
  battery stays the phone's too: its conditions and mobile data, read from the phone's own settings (`ownSettings`) and changed in its own
  engine (`QueueStore.changeHere`), which is also what the phone's folder watching, conditions and jobs go by meanwhile (`Swirl.ownSettings`);
  the server's conditions are on its Queue page. A server's history is shared as the same file its engine would make, made on the phone
  from `history.get` (`ServerHistory.kt`), and a server's backups stay on it: a new one goes into a folder there with a password, an
  automatic copy opens by its name, and a restore says plainly first that it replaces what the server has. A folder on the server, such as a category's
  place, a folder kept in step, where something that's added goes or the download folder, is typed (`ServerFolders.kt`, `PlaceRow` with
  `server`), since the phone can't browse it, and the server checks it; nothing asks for a folder of the phone's then. A folder in one of the
  server's cloud connections is browsed there (`cloud.list`), which needs `control`: without it the place offers none of them and
  says why. The cloud browser asks the server what each connection's service can do (`cloud.capabilities`) and offers only what the
  rights allow as well (`CloudCapabilities.allowedFor`): searching and the free space with `control`, renaming, moving, copying and
  links with `manage`; a copy goes through the server where its service can't copy by itself. A page whose files
  wait to be chosen is read on the server (`web.pageLinks`) and offered on the phone in the server's `web` state, in place of the server's
  own offer, and its files are added with `web.addPage` (`RemoteWeb.kt`); an address typed on the phone goes as `typed` only with `manage`,
  and a server's file can't be shown in the phone's Files, which the phone says when it's asked. A transfer's page, its parts and the settings follow the rights as the menus do: what this device may not change there shows its value without taking a touch, with a line that says why (`LocalMayChange`, `TransferRights.kt`, `ServerSettings.kt`), and every settings page of a server says whose it is; a server's peer is banned there with the right to control it, and its trackers are changed in all of its transfers with the right to manage it. A server's Connection page shows its port forwarding and reachability with "Try Again" and "Check from Outside" for a phone that manages it, which ask the server's router and about the server, and its switches for the router and Local Peer Discovery ask nothing of the phone's local network. A path on the server, for a watched folder, a backup, a blocklist's file or another app's folder, is typed or chosen from the folders the server's settings already name (`ServerPlaces.kt`). The server's page lists its paired devices, with when each was last used, and removes one at
  once for a phone that manages. The last value of each state
  is kept per server in the app's files that aren't backed up, and shows at once, as older, while it connects. The list of servers is
  `noBackupFilesDir/remote/servers.json`.
- Playing: the phone names the capability `stream`, and what a server plays comes as a stream (`swirl-stream://…`), which the player
  reads through the connection with `stream.read` in pieces of 1 MB from wherever it seeks (`ServerStreams.kt`, a Media3 `DataSource`
  in front of the others). A playlist that the server still converts is read the same way, its parts by their names next to it.
  Where the phone can't play a file as it is, or a smaller quality suits the line, the player offers the qualities that
  `stream.conversions` names (`ServerConversion.kt`), and plays the converted playlist through a `ForwardingPlayer` that shows the
  film's own time and starts the server again where seeking leaves what's converted.
  Closing the player closes the stream there (`cloud.stopPlaying`).
- Notifications while the app runs: the servers that aren't shown each have a connection of their own while the app's engine runs, which
  watches only `completed`, `failed`, `mediaCompleted`, `mediaFailed`, `webCompleted`, `webFailed` and `uploadsFinished`, never a state
  (`RemoteControl.watch`). What they say is a notification with the phone's own choices, "… on “server”", and touching it shows that
  server and what it's about (`ServerNotice.kt`, `Notifier.server`); the server that's shown tells with the events the screens get.
  A notification's buttons act on the place it's about, whatever the screens show by the time they're pressed (`CommandReceiver.intent`,
  `WidgetPlaces.perform`): Try Again in this phone's own engine for its own transfers, also while a server is shown, and on the shown
  server for a failure it told of, which `EngineSwitch` marks as that server's; the live update's buttons on the place it shows, and
  Resume All where everything was paused.
- Send To ("Send to …" in a transfer's menu, while this phone is shown, `ui/remote/SendTo.kt`, `Sending.kt`): the torrent file with its
  trackers from the phone's engine (`torrent.file`, at most 3 MB), otherwise the magnet link, with whether it runs, its order, labels,
  priority and the files that aren't downloaded as usual, on a connection of its own. One that runs here gets the phone as its peer there,
  with `control`, at the address of that connection (the TLS socket's own, never the relay's) and the port the phone listens on, while
  the route lets peers come to it; and it's forced here until the server says `completed` for it, the server is forgotten, or a week has
  passed (`SendHolds`, `noBackupFilesDir/remote/holds.json`), unless the person forced it already. Sending from a server to another one or
  back to this phone isn't offered on Android yet.
- Notifications while the app is closed: `RemotePush` takes a push that only names the server, connects, and tells of what finished
  since the kept state. It's behind the build flag `REMOTE_PUSH` (`-Pswirl.remotePush=true`), off, until the owner runs a push service.
- Widgets, tiles and app shortcuts (`widget/WidgetPlaces.kt`): a transfers widget shows what the screens show, this phone or a paired
  server, chosen when it's added and later in its settings (`WidgetSetupActivity`, Android's own list). Each place's summary is kept:
  the shown server's is current while its connection is, the others' are as they were when last shown and say "As of …", and this
  phone's own is read from its engine's last states while a server is shown (`EngineSwitch.localState`). A button acts on the place
  the widget shows: through the screens' engine, this phone's own (`callHere`), or a server's connection of its own for a moment
  (`RemoteEngine.once`), whose state afterwards goes to the widget; a refusal is a toast with the server's words. Buttons that the
  rights don't allow aren't there, and a server that isn't paired any more leaves nothing behind. Quick Settings tiles act on what the
  screens show and name the server, and one that the rights don't allow can't be pressed and says why. The app shortcuts for the
  newest transfers open the place they were from.

### Linux (built)

A small C shim over the system's OpenSSL 3 (`Packages/TorrentKit/Linux/COpenSSL`, linked only on Linux) does TLS on bytes in memory,
and Swift keeps the socket, its time limits and its buffers (`Linux/SocketTLS.swift`). Swift never sees OpenSSL's own types.

- Each side's context: `TLS_server_method` or `TLS_client_method` with `SSL_CTX_set_min_proto_version` and `…max_proto_version`
  at `TLS1_3_VERSION`; `SSL_OP_NO_TICKET`, `SSL_CTX_set_num_tickets(ctx, 0)`, `SSL_SESS_CACHE_OFF`, no early data, no
  compression or renegotiation; the self-signed certificate of `RemoteCertificate.make`, made anew at each start, and the key as
  PKCS #8; ALPN `swirl-remote`, which the server's own `SSL_CTX_set_alpn_select_cb` requires (anything else gets
  `no_application_protocol`) and both check again after the handshake, with the version.
- `SSL_VERIFY_PEER`, and `SSL_VERIFY_FAIL_IF_NO_PEER_CERT` on the server, with `SSL_CTX_set_cert_verify_callback` in place of
  OpenSSL's checks of chain, dates and names: it takes the first certificate's key with `i2d_PUBKEY` and hands it to Swift, which
  accepts only a P-256 key in its usual form (`PeerKey`) and decides by its SHA-256: the device by the key from pairing, the server by
  `RemoteGate.accepts`, so that an unknown key's handshake fails unless someone pairs.
- `SSL_export_keying_material(ssl, out, 32, "EXPORTER-Swirl-Remote", 21, NULL, 0, 0)` is the binding.
- Each connection has a queue of its own, which alone touches its OpenSSL state, and a non-blocking socket that the system says
  is readable or writable. Plaintext that came in waits up to 1 MB, and then the socket isn't read until it's taken; what waits to go
  out counts for `pendingBytes`, and past 64 MB the connection closes itself. A handshake has 10 seconds (12 for a device), a
  goodbye goes out with close_notify, and a connection is gone at the latest a second after it.
- `SocketListener` listens on numeric addresses with the rules of `RemoteGates`; `SocketConnector` opens connections from Linux,
  for the tests and later programs. `SocketWebContext` and `SocketListener(web:…)` are the same TLS for the web page below: the
  owner's certificate chain from PEM files or the server's self-signed one, without a certificate of the browser's, and plain
  `SocketStream`s instead of links.
- The server's key is a `SoftwareKey` in `<data>/keys/remote.key`, sealed with AES-256-GCM under a key derived from the key of the
  saved passwords (`SoftwareKey.sealed(with:)`), so it's as safe as they are with each `[keys] kind` (Docs/SERVER.md). With `none`
  it's kept as it is, readable only by the server's user. One that can't be opened stops the server rather than being replaced,
  since a new key means pairing every device again.

Swirl Server attaches all of it in one place, `RemoteControl` behind `RemoteAttachment` (`Server/Sources/SwirlServer/RemoteSeam.swift`):

- **A `RemoteServer` for each person**, with their own list of devices (`<their data>/Remote Devices.json`), their own rights for
  each device, and only their downloads as allowed folders, joined to their engine by `RemoteEngine` as on the Mac. One TLS
  listener with the server's key serves them all (`RemoteRoutes`): a connection goes to the person whose device's key it is, or to
  the one who pairs. Only one pairing is open on the whole server at a time. A device belongs to one person: one that pairs with
  another is removed from the first; one that's still the first person's goes there, so it's removed there before it pairs with
  someone else.
- An address may start a handshake only when every person's gate lets it, so growing waits and the limits for strangers hold
  for the whole server, whichever person's server saw the failure.
- Calls go to the person's engine (`ServerHost.engineCall`) once `RemoteServer` checked rights and folders. The engine's events
  reach `RemoteEngine` in their order, from the thread that reads that engine's messages; the server watches every topic of
  `RemoteTopics` from the start, the engine gives the states it has at once, and an engine that starts again is told again.
- After a restore that left settings and feeds for the next start, the server starts that engine again by itself ("Rights", the
  server's own pages): `Supervisor` sends it `restart`, which `EngineChild` takes like `stop` after its `backups` state said
  `restarting`, and launches it again as soon as it ended. One that doesn't end within `stop-within`, or 30 seconds, is ended. Calls of
  `swirl` on the server (`swirl backup restore`) take the same way through `Supervisor.call`.
- `swirl-server pair` and `swirl-server devices` reach the running server through `<data>/remote/control.sock`, in a folder only the
  server's user can enter, and only that user and root may connect (`SO_PEERCRED`); while it's stopped, `devices` changes the
  files itself. A removed device's connections end at once. On it go JSON objects with a `type`, each after four bytes of length
  as between the server and its engines, at most 1 MB: `pair` {user, rights} is answered `opened` {link, code, expires, key, user,
  rights}, and later `paired` {name, system, rights} or `ended` {reason: expired, closed, stopping}; `close`, or the connection's
  end, closes the pairing. `devices` {user} is answered `devices` {people: [{user, devices: [{id, name, system, app, rights,
  paired, lastUsed, key, isConnected}]}]}; `rights` {device, rights}, `rename` {device, name} and `remove` {device}, with `user`
  where it's needed, are answered `done` {user, device}. `device` may be the id's first four characters or more. What's refused is
  `refused` or `problem` {message}.
- `[remote]` in the settings file turns it on, says where it listens and whom it lets in (Docs/SERVER.md, "Remote control").
- `[web]` turns on the web page below, with the same servers, also without `[remote]`, which then starts no listener of its own
  (`WebPage`, Docs/SERVER.md "The web page"). A web device is added with `RemoteServer.addDevice` and a random key, which no TLS
  handshake can show; its socket is a `RemoteLink` (`WebSocketLink`) whose facts name that key, so the server greets it as that
  device and its rights, methods and topics are those of any other. Such a link never pairs (`RemoteLink.provesKey` is false for
  every link but RemoteKit's TLS ones): one whose device was removed after the upgrade gets `bye` `removed`, even while a code is
  open. The server's handler answers `remote.invite` first, and gives
  web devices the web port's `/play/` addresses, with `conversions`, in place of the engine's own on 127.0.0.1; a file that the
  engine names by its path still comes as a stream (the page asks with `forConverting`, which gives it an address of the engine's
  instead), and a website's address as it is. Each person's sign-ins are `<their data>/Web Sign-ins.json`,
  sealed as `remote.key` is; `swirl-server invite` reaches the server through the control socket above, with `invite` {user,
  rights, name} answered `invited` {link, code, expires, user, rights}. A removed web device's passkeys, password and sessions go
  when its server says the devices changed.

## A relay (defined, not run)

For servers that can't be reached in any other way. The relay sees who connects to which server and when, and how much flows, but
not what: the connection between device and server is the same TLS as above, end to end, inside the relay's.

1. Both sides connect to the relay with TLS 1.3 and its own WebPKI certificate, protocol name `swirl-relay`, and speak frames as
   above. The relay first sends `{"type":"challenge","nonce":<32 bytes>}`.
2. The server registers on one connection: `{"type":"listen","key":<its SubjectPublicKeyInfo>,"signature":<ECDSA P-256 SHA-256 of
   "SwirlRelay1" ‖ nonce>}`. The relay checks the signature and keeps the room `SHA-256(key)`, which is the server's fingerprint: only
   the holder of the key can listen there.
3. A device sends `{"type":"connect","room":<fingerprint>}`. The relay tells the server `{"type":"incoming","id":<number>}` on its
   registration; the server opens another connection, answers the challenge with `{"type":"accept","id":…,"signature":…}`, and the
   relay then joins the two connections byte for byte. Device and server start their own TLS 1.3 inside, as if they were connected
   directly.
4. The relay limits connections and bytes for each address and each room, and ends a joined connection after 10 minutes without
   data.

On Apple's systems this needs TLS inside TLS, which Network.framework can't stack; the relay's connection would use a framer of its
own under the inner TLS. That's why it isn't built until the owner decides to run a relay.

## The web page

For every device without Swirl's app, the server offers a web page: transfers, adding, details, feeds, video and
audio, the cloud with playing and, for a browser that manages, its connections, the settings that may be changed from afar, the server's own pages (time plans and conditions,
route, watched folders, backups and moving in, bans and blocklists, statistics and diagnostics, under Settings, `Server/Web/js/screens/server.js`),
and the paired devices. It's in `Server/Web`: HTML, CSS
and JavaScript modules without a build step, without frameworks and without anything from other addresses. It speaks the language
above over a WebSocket, and people sign in with a passkey, or a password with a code. This section is what the server offers it;
the page builds to it, and `Server/Web/tests` checks the page's half.

### Where it's reached

- **Off until the person turns it on**, like remote control, with the same rule for addresses (see "Who can connect"). HTTPS on a
  port of its own, 7444 unless the person chose another, with TLS 1.3 and HTTP/1.1. Plain HTTP isn't answered, not even with a
  redirect.
- Browsers check the server's certificate by its name. The page is meant for a name with a certificate they trust: a Tailscale
  name with `tailscale cert`, or the owner's own name and certificate. With a bare address or the server's self-signed
  certificate the browser warns first, and **passkeys don't work** there: WebAuthn needs a name (its RP ID can't be an address) and
  refuses pages with certificate errors. A password with a code still works, and the page says why passkeys are missing.
- The Host header has to be one of the server's own names or addresses with the port, for every request (`WebGuard.allows`).

### Files

- The page's files are the folder `Server/Web`, installed as `share/swirl/web`, without `tests/`, `package.json` (which only tells
  Node that the files are modules, for the tests) and names that start with a dot. Only `.html`, `.js`, `.css`, `.json`,
  `.webmanifest`, `.svg` and `.png` are served, with their types (`text/javascript` for `.js`, `application/manifest+json` for
  `.webmanifest`) and `charset=utf-8` for text. Nothing else is reachable, and there are no listings.
- At start, the server reads them all and answers `GET /files.json` with
  `{"version": "<hex>", "files": {"/index.html": "sha256-<base64>", "/js/app.js": "sha256-<base64>", …}}`: every file by its path
  with the SHA-256 of its bytes, and a version that's the SHA-256 of that list. The service worker checks every file against it,
  so the page is only ever used whole and as it was installed.
- `GET /` is `/index.html`. Files have their hash as `ETag` and `Cache-Control: no-cache`, so the browser asks each time and gets
  `304` while nothing changed. `/`, `/index.html`, `/files.json`, `/sw.js` and everything that isn't a file get `no-store`.

### Signing in

A sign-in for the web belongs to a **web device**: an entry in the list of paired devices with `system` "web", a name, rights and
when it was last used, which managers rename, change and remove like the others (`remote.devices`, `remote.setRights`,
`remote.removeDevice`; `remote.leave` from the page removes its own). Removing it ends its sessions at once, and deletes its passkeys
and its password.

**Invitation.** Opening pairing for a browser makes a link `https://<name>:7444/#invite=<secret>` and an eight-digit code, which
work once and for five minutes, with the rights the person chose. It's opened on the server (`swirl-server invite <person>
[--rights look|add|control|manage]`), or from a device that manages with `remote.invite` {rights, name?} → {link, code, expires},
where `name` suggests the sign-in's name. One invitation is open on the server at a time, and a new one ends the one before. The
secret (16 random bytes, base64url) stays in the fragment, so it's never in an address the browser sends or in a log. The page
sends it, or the typed code:

| Request | Body | Answer |
| --- | --- | --- |
| `POST /api/invite` | `{secret}` or `{code}`, and `device` {name, system} | `{invite, person, name, rights, expires, passkeys, totp: {secret, uri}}` |
| `POST /api/passkey/register-options` | `{invite}` | `{publicKey}`: PublicKeyCredentialCreationOptions |
| `POST /api/passkey/register` | `{invite, credential}` | a session |
| `POST /api/password/register` | `{invite, name, password, code}` | a session |

- `invite` is a token for the next ten minutes. `name` is a suggestion for the sign-in's name, unique on the server. `passkeys` says
  whether this address can use them (a name, not an address).
- `totp` is a new secret of 20 random bytes in base32, and its
  `otpauth://totp/Swirl:<name>?secret=<secret>&issuer=Swirl&algorithm=SHA1&digits=6&period=30` for the authenticator app, which the
  page shows as a QR code. `code` proves that the authenticator has the secret. The password needs at least 10 characters.
- Three wrong typed codes end the invitation, as for pairing.

**Passkeys** (WebAuthn Level 2). The relying party's id is the name the page was reached at, without the port. Creation asks for a
discoverable credential (`residentKey` "required"), `userVerification` "required", `attestation` "none", and ES256 (-7), Ed25519
(-8) or RS256 (-257), with the web device's id as the user handle and its passkeys in `excludeCredentials`. Checking a sign-in
follows WebAuthn's section 7.2: the challenge (32 random bytes, used once, for two minutes), `type` "webauthn.get", the origin
`https://<host>` exactly, the hash of the RP ID, the flags for a person present and verified, the signature over
authenticatorData ‖ SHA-256(clientDataJSON) with the saved key, and a signature counter that goes up unless it's always 0 (a lower
one is refused, since the passkey may have been copied).

| Request | Body | Answer |
| --- | --- | --- |
| `POST /api/passkey/options` | `{}` | `{publicKey}`: PublicKeyCredentialRequestOptions, with an empty `allowCredentials` |
| `POST /api/passkey/sign-in` | `{credential, device}` | a session |
| `POST /api/password/sign-in` | `{name, password, code, device}` | a session |

- Binary members are base64url without padding, as in WebAuthn's JSON forms (`PublicKeyCredential.parseCreationOptionsFromJSON`,
  `toJSON()`): `challenge`, `user.id` and every credential's `id` in `publicKey`; `id`, `rawId` and every member of `response`
  (`clientDataJSON`, `attestationObject`, `authenticatorData`, `signature`, `userHandle`) in `credential`, which also has `type`
  and `response.transports`.
- The checks are `WebAuthn.register` (§7.1) and `WebAuthn.signIn` (§7.2) in `Server/Sources/ServerWeb`, with readers of their own
  for CBOR (no indefinite lengths, tags or floating point numbers) and JSON, which refuse names twice, more than 16 levels and
  anything after the value; attestation objects may have 64 KB and client data 16 KB. Another attestation format than "none" counts
  as "none", and its statement is never trusted. A key is a COSE key for ES256 (a point on P-256), Ed25519 or RS256 (2048 to 8192
  bits, PKCS #1 v1.5), kept exactly as the authenticator wrote it, with a credential id of at most 1023 bytes and eight transports
  at most. `ServerWebTests` tries each check on its own, with keys made in the test, and damaged input.
- **Passwords** are kept only as scrypt (N 2^15, r 8, p 1, 16 bytes of salt, 32 bytes out), the way backups use it, in the server's
  encrypted store. **Codes** are TOTP (RFC 6238: SHA-1, six digits, 30 seconds), one step either side, and each works once.
  A wrong name, password or code get the same answer after the same time, so none of them can be guessed alone.
- There are no recovery codes: whoever lost their authenticator gets a new invitation.

**Sessions.** A session is the cookie `__Host-swirl=<32 random bytes, base64url>; Path=/; Secure; HttpOnly; SameSite=Strict`, with
`Max-Age` until it ends. The server keeps only its SHA-256. It ends after 7 days without use, 30 days after signing in, when the
person signs out, and when the web device is removed. Every answer that's "a session" is `200` with the cookie and

```json
{"person": "anna", "device": {"id": "…", "name": "Anna's laptop", "rights": "control"}, "expires": 1767225600,
 "server": {"id": "…", "name": "Swirl Server", "version": "0.31"}}
```

| Request | Answer |
| --- | --- |
| `GET /api/session` | the same, or `401` with `{"passkeys": true}`, which says whether to offer them |
| `POST /api/sign-out` | `204`; with `{"everywhere": true}` every session of this web device ends. The cookie is expired, and `Clear-Site-Data: "cache", "storage"` removes what the page kept |

Errors are `{"error": {"code", "message"}}`: `400` `invalid`, `401` `wrong` (a name, password, code or passkey) or `expired` (an
invitation, challenge or session that ended), `403` `forbidden` (the guard), `413` `tooLarge`, and `429` `wait` with `Retry-After`
and `retryAfter` in seconds. Every failed try makes the next one from that address, and for that name, wait 1, 2, 4 … seconds, at
most 15 minutes, as `RemoteLimits` does. Bodies are JSON with `Content-Type: application/json`, at most 64 KB.

### Calls and live updates

`GET /api/socket` upgrades to a WebSocket (RFC 6455) with the subprotocol `swirl-web.1`, for a session's cookie only. Each text
message is one JSON object, which is exactly one message of "Messages" above, and `RemoteServer` runs over it as over TLS: the
session takes the place of what TLS proves.

1. The page sends `hello` {versions [1], capabilities ["patch", "once"], device {name, system, app}}. `intent` "pair" is refused.
2. The server answers `welcome` with `device` (the web device), `methods` and `topics`, by its rights.
3. Then the rest: `call` and `answer`, `watch` and `unwatch`, `state`, `change` and `resync`, `event`, `device`, `ping` and `pong`,
   and `bye`.

- The page watches every state, and the events `completed`, `failed`, `mediaCompleted`, `mediaFailed`, `webCompleted`, `webFailed`,
  `uploadsFinished` and `problem`, which it shows while it's open. It also names `web`, `categories`, `route`, `backups` and `watchedFolders`, which a server that has them offers. A link that
  someone typed goes as `typed` only from a browser that manages.
- Messages from the page are at most 4 MB, from the server 16 MB. A binary message ends the connection with `bye` `invalid`.
- Signing out, an ended session and a removed web device end its sockets at once, with `bye` `expired` or `removed`.
- The page gives `once` to every call that changes something, and sends it again on the next connection when the answer didn't
  come, for up to 9 minutes; the server keeps the answers for 10. Calls that only read go without `once`.
- Torrent files go as `torrent.inspect` {base64}, so they can be up to 3 MB.
- While a transfer's details are open, the page asks `torrent.details` every two seconds.

### Playing

On this connection, `torrent.streamURL`, `media.playURL` and `cloud.playURL` answer, where the engine gives one of its own addresses
on 127.0.0.1, with an address relative to the page,
`/play/<secret>/<name>` (and `type` where there is one), which the web port serves as well, only with the session's cookie in
addition to the secret: ranges, and `?convert=1080p|720p|480p|audio&start=<seconds>` as in
[SERVER.md](SERVER.md#watching-from-the-server). `conversions` in the same answer names the qualities the server converts to
(`1080p`, `720p`, `480p` and `audio`, or none while `[streaming] conversions` is 0 or FFmpeg's guard isn't among the tools), and
the page offers only those. The page
plays what the browser can play in its own player, and asks the server
to convert what it can't, or to the smaller quality the person chooses. An address elsewhere isn't played, since the page loads
nothing from other addresses. `cloud.stopPlaying`
comes with the address as the page got it, which the server turns back into the engine's own before it passes the call on.
The page asks `media.playURL` with `forConverting` ("Converting while it plays" above), so that a finished video or song comes at
such an address too and converts like the others; once its player closes, the page lets go of it with `cloud.stopPlaying`, as of a
part that's still downloading or a file in the cloud.
Where the server answers with a stream instead ("Playing from the server" above: `swirl-stream://`, `stream.read`), such as a
server from before `forConverting` for a finished file, the page plays
it through its service worker, which answers the player's requests for `/stream/<id>/<name>` with ranges of at most 1 MB that the
page reads over the socket; converting isn't offered then.

### Headers

Every answer has `WebGuard.headers`, with this policy in place of its `Content-Security-Policy`:

```
default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; media-src 'self'; font-src 'self';
connect-src 'self' wss://<host>; manifest-src 'self'; worker-src 'self'; form-action 'none'; frame-ancestors 'none';
base-uri 'none'; require-trusted-types-for 'script'; trusted-types swirl
```

and also `X-Frame-Options: DENY`, `Strict-Transport-Security: max-age=31536000`, `Permissions-Policy: camera=(), microphone=(),
geolocation=(), usb=(), payment=(), publickey-credentials-get=(self), publickey-credentials-create=(self)`, and `Cache-Control` as
under "Files". `<host>` is the Host header that the guard accepted.

- `OPTIONS` is refused, and there's never an Access-Control-Allow-Origin.
- Everything but `GET` and `HEAD` needs `Origin: https://<host>`, `Sec-Fetch-Site: same-origin` where the browser sends it, and
  `Content-Type: application/json`, which no other website can send without asking first. The WebSocket's upgrade is checked the
  same way, although it's a `GET`.

### What the page keeps

- The last state of each topic, in IndexedDB, so that it shows at once, marked as older, while the page connects; and the
  person's choices for the page (language, look, sorting) in localStorage. Signing out, an ended session and a removed web device
  delete all of it.
- The service worker (`/sw.js`) keeps only the page's own files from `/files.json`, each checked by its hash, and never an answer:
  `/api/` and `/play/` always go to the server.

## The Mac as a server

The app and its background part answer paired devices (Settings › Remote Control). Whichever of them holds the library runs the
server, with the same key, the same paired devices and the same choices, so a device doesn't notice which one it reached. Pairing
only opens in the app, which shows the code.

- **The same dispatcher.** The Mac app compiles the Android bridge's dispatcher (`Android/Bridge/Sources/SwirlBridge`, without its
  `Model`, `Host.swift`, `Host+Server.swift`, `MediaServiceClient.swift` and `Support.swift`, which are Android's and Linux's). The
  engine there doesn't make stores of its own: `Engine.host(_:)` takes `SwirlHost`'s, which the host started and hooked already, and
  `Engine.release()` gives them back. A device gets exactly the methods and events of `Docs/MOBILE.md`, from the same code that
  Android's app and Swirl Server run. What only Android reports, such as `app.network`, isn't there.
- **Events.** The engine watches the states that devices watch (`settings`, `media`, `feeds`, `feedRules`, `cloud`, `uploads`, `sync`,
  `unfinished`, `categories`, `web`) as it does on Android, and turns what `SwirlHost`'s hooks hear into `update`, `completed`, `failed`,
  `mediaCompleted`, `mediaFailed`, `webCompleted`, `webFailed` and `uploadsFinished` (`HostEvent`). The window's problems become `problem` and stay for the window. They go to
  `RemoteEngine`, which reads them only while a device is connected, and to `RemoteServer`, which sends merge patches.
- **Calls** go through `Engine.answer` on the main actor, after `RemoteServer` checked the device's rights and every path.
- **Folders** a device may name are those Swirl uses on this Mac: the download folder, the unfinished folder, the categories'
  folders and unfinished folders, the watched folders and where they move what they added, and the backups' folder. They follow
  the settings.
- **Its key** is `RemoteIdentity` in the keychain (`app.bitrig.swirl.remote`), which both processes read. The paired devices are in
  `Remote Devices.json` in the library. The choices are `remoteControl`, `remoteControlReach` and `remoteControlPort` in the app's
  defaults. Bonjour announces the Mac's name.
- **The route** decides where it listens ("Apple (built)"): everywhere while remote control goes direct, only on the route's
  interface while it's bound, where "Listening on" shows only that interface's addresses, and not at all through the proxy, while
  the VPN it needs isn't there or while remote control is off in the privacy settings. Then the page says why, and it starts by
  itself once the way lets it.
- **Turning it off**, quitting, and handing the library over end every connection with `shutdown`, save the devices, and let
  go of the port; the next process waits a few seconds for it if it has to.

## Other programs and the command line

Two ways to control a server don't use this connection, and are weaker for it (Docs/SERVER.md has them for owners):

- **The interfaces of Transmission and qBittorrent** (`Server/Compatibility`), for programs made for those clients.
  They have no keys and no pairing, only a password that the settings file keeps as a scrypt hash, so they're off until the file
  turns them on, and then answer the home network by the rules of "Who can connect" (`home`, or `home-and-vpn`; never
  `anywhere`), or a reverse proxy with HTTPS that the owner names. Their rights are a set like a device's, `add`, `control` and
  `delete` beside looking, and never `manage`; folders are checked with `FolderRule`, and no setting but the speed limits
  changes. Against websites they follow `WebGuard`'s idea with each client's own rules: the Host header, Transmission's
  `X-Transmission-Session-Id` and qBittorrent's `Origin` and `Referer` checks, and growing waits after failed sign-ins as here.
- **The command line** `swirl` is a paired device like a phone when it controls another computer: `RemotePairing` with the QR
  code's link or the code, then `RemoteConnection` with `once` keys, through `SocketConnector` on Linux and `TLSConnector` on the
  Mac. On the server itself it uses a Unix socket that only the server's user and group can open instead, and remote control's
  own socket for `pair` and `devices`.

## Tests

`Tests/RemoteKitTests`, with links in memory, so nothing depends on the network or the machine's speed:

- `CPaceTests`: the draft's test vectors for `prepend_len`, `lv_cat`, ordered concatenation, the generator string, its hash, the field
  element and the generator (Elligator 2), both shares, the secret, both transcripts and both session keys, and points of low order
  (B.1.10); the field's arithmetic; pairing by code with a wrong code, someone in between and another connection.
- `FramingTests`: damaged JSON and frames, frames that come a byte at a time, frames that say they're too large, garbage instead of a
  greeting, and versions.
- `PairingTests`: QR codes and damaged ones, typed codes, pairing by QR code and by code, a wrong secret, an expired code, a code
  used twice, three wrong codes, someone in between, a recorded pairing played again.
- `ServerTests`: the rights of every kind of device, allowed folders with links, no passwords, a call sent twice on one connection,
  a call sent again after a lost connection, removing a device, managing devices from afar, states and changes, a gap, growing
  waits, limits for strangers, and the web page's rules.
- `RemoteEngineTests`: a server in front of a dispatcher that answers like the bridge: the bridge's codes, rights for each argument,
  every folder inside the settings, events as states and merge patches, one-time events only while someone is connected, a
  removed device's connections and streams, playing through the connection, files in pieces, streams that only their own device
  reads, parts of a playlist, stopping what the cloud plays, no `once` for pieces, and two reads at once. `StreamInputTests`:
  damaged addresses, links and ranges. `LosingRightsTests`: a device whose rights drop below `control`, and then a removed one,
  whose conversions and streams end at once, with what the cloud played for it.
- `MergePatchTests`, `AddressTests`, `CertificateTests` (also through Apple's own certificate parser).
- `RemoteRouteTests` (Apple's systems): remote control's way with a router of their own: waiting for the VPN and saying why,
  bound to it or not at all, off at once, an exception for the home network, the proxy only by address and through the relay,
  neither listening nor looking through the proxy, a connection that ends as the way changes, and a search that follows it. With
  `SWIRL_REMOTE_TLS=1`, `TLSTests` also shows that a paired connection and its listener end once a VPN is required and missing,
  and that neither starts again.
- `RemoteModelTests`: the bridge's JSON for a transfer, the statistics and the details, member for member; what's missing, unknown
  members and states, wrong kinds, transfer IDs that aren't any, piece maps that don't add up, lists that are too long; the
  arguments of adding; changes shown at once, taken back, kept until the server shows them, and the queue's order; and, against a
  server in memory, a change before its answer, a refusal, a call cut off before its answer that isn't done twice, what the rights
  don't allow, adding a torrent file, and the last known state from the cache while the server can't be reached. `ServerStatesTests`:
  the states of feeds and their rules, video and audio, uploads and the cloud, member for member, with damaged items, lists that are
  too long, names that aren't ids and credentials that must not come through; the settings pages' parts of the statistics; and
  which settings are the server's and what `settings.set` sends. `ServerListsTests`: the states of categories, unfinished uploads
  and folders kept in step, the previews of rules and names, and the paired devices, member for member, with damaged items, lists
  that are too long, ids that aren't any, words with control characters, and a key that must not come through. `ServerWebTests`: the
  `web` state, member for member, and the answers of `web.inspect`, `web.pageLinks` and adding, with damaged downloads, ids that could
  name a path, addresses that aren't any, numbers out of range, words with control characters and lists that are too long.
  `ServerWebRightsTests` (RemoteKitTests): the right of every `web.*` method, a typed address that needs `manage`, folders in the
  arguments, and downloads that travel by id.
  `ServerConnectionsTests` (RemoteKitTests): `cloud.connect` and `cloud.remove` need `manage` whatever they carry, and a device with
  less never reaches the engine; the server's key asked about, then trusted with the same form; no password in the answer; a key of
  another device's hardware refused; damaged forms refused by name before the engine reads them; the form's shape as the bridge reads
  it; and the answer, the fingerprint and what the `cloud` state keeps of a connection, read from damaged values without harm.
  `ConnectionCommandTests` (Server's CommandLineTests): `swirl connections`, whose secrets never come from the arguments and are read
  from standard input or the terminal, the server's key asked about only in a terminal, and the server's list shown without its
  control characters. `ServerConnectionTests` (iOS tests): what the apps' form sends for a server's connection, kept credentials, the
  encryption that's turned off, the SSH options that changed, and the server's errors in this device's words.
  `ServerPagesRightsTests` (RemoteKitTests): the right of every method of the server's own pages and those never offered, a device
  that only looks and can't change time plans, paths outside the allowed folders in backups, imports and blocklists, `allowedFolders`
  only for a restore and an import and as the server has them, a backup from afar that's always encrypted, a diagnostics report
  without addresses or the device's own words, and what `Redaction.withoutAddresses` takes out and leaves.
  `UploadsAndSpaceRightsTests` (RemoteKitTests): `cloudSeeding.estimate` with `look`, `torrent.space` with `add` and `uploads.compare`
  and `uploads.clear` with `control`, none of them with a path, an address or an argument that needs more, each refused below its right
  and listed in the welcome from it on, and `torrent.file`, the `pairingCode.` and `ssh.` methods and the `app.` ones never offered.
  `ServerNearbyTests` (RemoteKitTests): the methods that name addresses, `internetOnly` for each right below `manage` whatever the
  device sent, a device that may only look, and finished uploads that reach the devices. `OwnPeerTests` (RemoteKitTests): a device
  that names itself as a peer at the address its connection comes from, as both kinds of socket write it, and nobody else in the
  server's network, no system's port, no loopback and none of the server's own addresses; and the device's address next to a server's,
  also from the addresses that Android's app reports, and damaged ones of those.
  `SendHoldsTests` (RemoteModelTests): what a device keeps seeding for the servers it sent transfers to, until each one has it, a
  week has passed or the server is gone. `NearbyTests` (NetworkRouteTests): every
  range nearby, local names, names that read as numbers, addresses that aren't on the web, and the relay's access for the tools,
  which refuses this device by number and by a name that leads there. `TrackersFromAfarTests` (TorrentEngineTests): a tracker on this
  Mac that one from afar never asks, every hop and redirect, marks that follow their trackers, and a link's peers.
- `PeerKeyTests`: the keys that Linux's TLS takes (only P-256 in its usual form: not compressed, not another curve, not off the
  curve, nothing before or after), the pin, and the sealed server key with another secret, changed or cut short.
  `ServerSeamTests`: two people behind one listener, as Swirl Server wires them: rights and folders before a person's engine, one
  person's downloads closed to another's devices, keys that only get through for their owner, and waits that hold everywhere.
- `MulticastDNSTests`: what the responder answers (the service with everything a device needs, the instance, the host, the list),
  what it leaves out (others' names, what the asker knows), answers to plain resolvers, probes, goodbyes, conflicts and new names;
  and damaged messages: cut short, pointers to themselves, forwards or past the end, extended labels, names over 255 bytes, too many
  records, other opcodes, values of the wrong length, bytes after the end, every part of a message, and noise.
- Swirl Server's `ServerWebTests`, with nothing but data: TOTP against RFC 4226's and RFC 6238's values, Base32, the window and
  codes that work once; WebSocket's upgrade with RFC 6455's example, frames that come a byte at a time or in pieces with a ping
  between, and damaged ones (no mask, reserved bits, unknown opcodes, lengths that aren't the shortest or too large before the
  payload comes, control frames in pieces, text that isn't UTF-8, broken close frames, noise); the Host, `Origin`,
  `Sec-Fetch-Site`, `Content-Type` and lengths of requests; the cookie and how long sessions last; sealed sign-ins; the files,
  `/files.json`, ETags and caching; invitations, three wrong codes, setups, challenges, growing waits and sign-in names.
- `SocketTLSTests` (Linux only, with every run): pairing and calls over OpenSSL on loopback, the same binding and keys on both sides,
  a large message, a goodbye, a server with another key, a device nobody paired that gets no further than the handshake and makes
  its address wait, and plain bytes that get no answer.
- `TLSTests`: TLS 1.3 over loopback with identities in the keychain, pairing by both ways and a server with the wrong key. They
  only run with `SWIRL_REMOTE_TLS=1`, since a test process may not be allowed to use the keychain.
- Android's `RemoteTest` (app unit tests): frames that come a byte at a time, of other kinds and too large; damaged JSON; RFC 7396's
  examples and the lists by id; the trust manager's pin check; QR links and damaged ones, the proof, the code's digits and `lv_cat`;
  the rights table; and `RemoteClient` against a server in memory: growing waits, a call cut off and sent again with its key, a
  removed device that stops trying. `ServerFinderTest`: where the route lets finding servers nearby look, and why not elsewhere.
  `ServersFromHereTest`: the calls a server's pages leave to this phone or refuse, the port switch of a server, what Send To adds there
  with the file or the link and how it refuses a server's odd answers, the peer it names, what the phone keeps seeding and when that
  ends, damaged holds, and the news of servers that aren't shown, with events that aren't news and words that are cut.
  `ServerCloudTest`: what a server's cloud browser offers with each right.
- The iPhone's and iPad's `ServerCloudTests` (`iOS/Tests`, also for the Mac's code it shares): each of a server's cloud methods with
  the bridge's arguments, against answers in memory; items that can't be read, more of them than a move moved or a search finds,
  links that aren't web addresses and counts that make no sense, refused or cut; the free space in this device's own words; what a
  service can do, without the names and lifetimes this version doesn't know; what each right leaves of it; and a folder in a
  server's cloud as the place of new transfers, in the form the bridge reads.

## Not built yet

- The apps' screens are built on the Mac, iPhone, iPad and Android (above), with categories, unfinished uploads, folders kept in step, web
  downloads, the paired devices and playing what a server converts, and so is Swirl Server's half on Linux. Android has no camera of its own, and pairs
  from Android 12 on. Android sends transfers to a server only while this phone is shown: from a server to another one, or back to
  this phone, it's the Mac, iPhone and iPad that do it. Send To chooses no place on the server: what it sends goes where the server
  puts new transfers, and no cloud folder can be picked for it there.
- Sending to a server straight from a share extension, a widget or a control while Swirl is closed: only the app holds the
  device's key, so the Share sheet hands it to the app, the Mac's widgets and controls say to open Swirl, and on the iPhone and iPad
  the system wakes the app for them. A server that isn't shown has no current summary in the widgets: it's as of the last time it
  was. The iPhone's and iPad's Live Activity can't follow a server while Swirl isn't on screen, because iOS ends the connections.
- Notifications while the app is closed, which need a service of the publisher's, and the relay. Android's
  half of it is built behind `REMOTE_PUSH`, and the iPhone's and iPad's behind `SWIRL_REMOTE_PUSH` (above).
- The pages for a server's time plans and conditions, route, watched folders, backups and moving in, bans, statistics and diagnostics
  are built on the Mac, iPhone and iPad, on Android with its blocklists and trackers (above), and on the web page with its blocklists,
  but without the extra trackers' settings. What else the web page doesn't have is in [SERVER.md](SERVER.md), "What isn't there yet".
  A device can't list the folders a server allows, so they're typed or picked among those it's known to allow. A change to the
  watched folders is refused while one of the server's watched folders lies outside them, since the whole list is checked. On Android, the
  week of a server's time plans draws now by the phone's clock.
- The independent audit has to cover this before remote control and the web page are offered to everyone.
