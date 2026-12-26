# Host and guest agent protocol

The host (`mawd`, and the client library in `MawProtocol`) talks to the guest agent,
`maw-agent`, over vsock. This document specifies protocol version **15**. The code is in
`Sources/MawProtocol` (both sides) and `Sources/MawAgentKit` (the agent). Version 2 added the
user a session runs as, its program (a command, a shell command line, or a login shell), its
locale, and the input window, with which `signal` and `resize` overtake queued standard input
([0016](decisions/0016-input-window.md)). Version 3 adds the dial-back: the `dialBack`
request, its `dialedBack` reply, the `dialBackNonce` frame, and the `dialBackFailed` error.
Every session runs on a connection that the agent dials. Version 4 adds `foregroundQuery` and
`foregroundProgram`. Version 5 adds `sample`, its `sampled` reply, and the `sampleFailed`
error ([0020](decisions/0020-distribution-figures.md)). Version 6 adds `macShareMounted` to
`agentInfo` ([0021](decisions/0021-mac-share.md)). Version 7 adds `exec`'s `fallsBackToHome`
and `started`'s `workingDirectoryFallback`, gives `~` in `workingDirectory` its meaning, and
starts a login shell in a working directory through the agent as `runuser -l`'s shell helper
([0022](decisions/0022-working-directory-and-logind.md)). Version 8 adds the forwarding
channel: the `forwarding` request, `listeners`, `connect`, `connectFailed`, and the host's
vsock port 19801 ([0023](decisions/0023-localhost-forwarding.md), [Forwarding](#forwarding)).
Version 9 adds the DNS channel: the `dns` request and the `dnsQuery` and `dnsAnswer` frames
([0024](decisions/0024-dns-through-the-mac.md), [DNS](#dns)). Version 10 carries forwarded
connections as framed byte streams, `streamData` and `streamEnd`
([Framed byte streams](#framed-byte-streams)). Version 11 adds the interop channel: the
`interop` request, the `mac…` messages, and the host's vsock port 19802
([0025](decisions/0025-mac-commands.md), [Interop](#interop)). Version 12 adds the clipboard
and open requests: `macStart`'s programs `clipboard` and `open`, `macAccepted` and
`macStreams` with no stream, and their refusal codes
([0026](decisions/0026-clipboard-and-open.md)). Version 13 adds `setClock`, its `clockSet`
reply, and `clockFailed`; `agentInfo`'s `featuresOff` and `swapActive`; `sampled`'s
`defaultUser`; and the refusal `switchedOffInGuest`
([0030](decisions/0030-guest-settings-and-lifecycle.md)). Version 14 adds `stopReadiness` and
`packageAudit`, their replies `stopReady` and `packagesAudited`, and the errors `readinessFailed`
and `auditFailed` ([0031](decisions/0031-stopping-a-busy-guest.md)). Version 15 changes no
message: the guest's `mac` and `pbpaste` report output that did not reach Linux in full, and
the host drops keys that arrive for a terminal whose program has closed it
([0025](decisions/0025-mac-commands.md), "Correction of 2026-12-19").

## Transport

- The agent listens on vsock port **19799** (`0x4D57`, "MW" in ASCII).
  `AgentProtocol.vsockPort` defines it. It accepts connections only from the host, context ID
  2, and closes any other before reading from it (docs/security.md).
- Each request uses a connection of its own. An exec session holds its connection until the
  process ends. `info`, `sample`, `shutdown`, and `dialBack` each use a short connection that
  the agent closes after replying.
- In reply to `dialBack`, the agent connects to the host's vsock port **19800** (`0x4D58`,
  `AgentProtocol.dialBackPort`); see [Dial-back](#dial-back).
- For each forwarded connection, the agent connects to the host's vsock port **19801**
  (`0x4D59`, `AgentProtocol.forwardingPort`); see [Forwarding](#forwarding).
- For each stream of a Mac program, the agent connects to the host's vsock port **19802**
  (`0x4D5A`, `AgentProtocol.interopStreamPort`); see [Interop](#interop).
- The guest's DNS queries reach the agent on `169.254.77.53`, port 53, over UDP and TCP inside
  the guest, and travel to the host on the DNS channel, a connection that the agent dials; see
  [DNS](#dns).
- The host opens connections with `VirtualMachine.connectToAgent(timeout:)`, which retries
  every 20 ms while the agent is not listening yet, until the deadline. It uses them only for
  `info`, `sample`, `shutdown`, and `dialBack`, whose replies are small. Every exec session, in `maw`,
  in provisioning, and in `mawd debug-boot`, runs on a connection that the agent dials:
  `VirtualMachine.openSessionConnection(connectTimeout:)` sends `dialBack` and returns the
  dialed connection. Either descriptor is a plain connected stream socket, independent of the
  `VirtualMachine` object.

## Framing

Every frame has this layout:

```
+----------------+--------+------------------------+
| length: u32 BE | type:  | payload: length bytes  |
|                | u8     |                        |
+----------------+--------+------------------------+
```

`length` counts the payload only, not the type byte. The largest payload either side accepts
is **1 MiB** (`AgentProtocol.maximumPayloadSize`). A receiver checks the length and the type
as soon as the five header bytes have arrived, before reading the payload.

| Type | Name | Direction | Payload |
|------|------|-----------|---------|
| `0x01` | `version` | both | the sender's protocol version, 4 bytes, big-endian |
| `0x02` | `control` | both | a control message, JSON, UTF-8 |
| `0x03` | `stdinConsumed` | guest to host | standard input the agent has written to the process, or discarded, since its last `stdinConsumed` frame: a byte count, 4 bytes, big-endian |
| `0x04` | `dialBackNonce` | guest to host | the nonce of a `dialBack` request, exactly 32 bytes; the first frame on a connection the agent dials. A header that declares any other size is a protocol error as soon as it arrives. |
| `0x05` | `dnsQuery` | guest to host | on the DNS channel: a tag, 4 bytes, big-endian, then one DNS query; 5 to 65,539 bytes in all (`AgentProtocol.maximumDNSFramePayload`). A header that declares another size is a protocol error as soon as it arrives. |
| `0x06` | `dnsAnswer` | host to guest | on the DNS channel: the tag of a `dnsQuery`, then the response to it, in the same layout and with the same sizes |
| `0x07` | `streamData` | both | on a framed byte stream ([Framed byte streams](#framed-byte-streams)): 1 to 131,072 bytes of the stream (`AgentProtocol.streamChunkSize`). A header that declares another size is a protocol error as soon as it arrives. |
| `0x08` | `streamEnd` | both | on a framed byte stream: the end of the sender's direction, with no payload |
| `0x10` | `stdin` | host to guest | raw bytes for the process's standard input |
| `0x11` | `stdout` | guest to host | raw bytes from standard output, or from the terminal |
| `0x12` | `stderr` | guest to host | raw bytes from standard error (pipe mode only) |

Senders split data into frames of at most **32 KiB** (`AgentProtocol.maximumDataChunkSize`).
An empty data frame is valid and has no effect.

## Handshake

1. As soon as the connection is open, each side sends a `version` frame. Neither waits for
   the other first. The host sends its one request, `exec`, `info`, `sample`, `shutdown`, or
   `dialBack`, right after its `version` frame, without waiting for the agent's version,
   which would cost a round trip.
2. Each side reads the first frame. It must be a `version` frame with a 4-byte payload.
3. If the versions differ, the agent sends an `error` control message with code
   `versionMismatch`, `hostVersion`, and `guestVersion`, and closes the connection without
   reading the request. The host reports `MawError.guestAgentVersionMismatch(host:guest:)`,
   whose suggested fix is to install guest files built from the same commit, with
   `scripts/fetch-guest.sh` or by rebuilding them.
4. Otherwise the agent reads the request and answers it. The host reads the reply only after
   it has checked the agent's version.

The agent closes a connection that has not completed the handshake and sent its request
within 10 seconds.

## Control messages

A control message is a JSON object with exactly one key, the message name. Its value is an
object with the message's fields; messages without fields have an empty object. Unknown
names, missing required fields, and wrong types are protocol errors.

```json
{"signal":{"name":"INT"}}
{"exited":{"code":3}}
{"info":{}}
```

### Requests (host to guest, first message after the handshake)

| Message | Fields | Reply |
|---------|--------|-------|
| `exec` | `program`: one of `{"argv": [string]}`, `{"shellCommand": string}`, `{"loginShell": {}}`, required. `user`: string, default: the distribution's default user. `locale`: string, the host's preferred locale, optional. `environment`: {string: string}, default `{}`. `workingDirectory`: string, default: the user's home directory; `~` and `~/<path>` are the home directory and a path under it. `fallsBackToHome`: bool, default `false`, written only when true: the session starts in the home directory if it cannot enter `workingDirectory`. `terminal`: `{"rows": u16, "columns": u16}`, absent for pipe mode. | `started`, then the session; or `error` |
| `info` | none | `agentInfo` |
| `sample` | none | `sampled`, or `error` (`sampleFailed`); see [Sample](#sample) |
| `setClock` | `nanoseconds`: i64, the Mac's time since 1970 | `clockSet`, or `error` (`clockFailed`) |
| `stopReadiness` | none | `stopReady`, or `error` (`readinessFailed`) |
| `packageAudit` | none | `packagesAudited`, or `error` (`auditFailed`) |
| `shutdown` | none | `shutdownAcknowledged`, or `error` (`shutdownFailed`) |
| `dialBack` | `nonce`: 64 lowercase hexadecimal digits, the 32 bytes of the nonce | `dialedBack`, or `error` (`dialBackFailed`); see [Dial-back](#dial-back) |
| `forwarding` | none; only on a connection that the agent dialed | `listeners`, then the channel; or `error` (`busy`, `protocolViolation`); see [Forwarding](#forwarding) |
| `dns` | none; only on a connection that the agent dialed | the channel; or `error` (`busy`, `protocolViolation`); see [DNS](#dns) |
| `interop` | none; only on a connection that the agent dialed | the channel; or `error` (`busy`, `protocolViolation`); see [Interop](#interop) |

### During an exec session (host to guest)

| Message | Fields | Effect |
|---------|--------|--------|
| `stdinEOF` | none | Pipe mode: closes the process's standard input once the queued input is written. Terminal mode: writes the terminal's end-of-file character (VEOF, normally Ctrl-D), as ssh does. `stdin` frames after it are discarded, and a second `stdinEOF` has no effect. |
| `signal` | `name`: signal name without `SIG`, such as `"INT"` | Sends the signal at once. Pipe mode: to the process group. Terminal mode: to the terminal's foreground process group. |
| `resize` | `rows`, `columns`: u16 | Terminal mode: sets the window size at once, and the kernel sends SIGWINCH. Pipe mode: ignored. |
| `foregroundQuery` | `id`: u32 | Asks which program runs in the foreground of the terminal. The agent replies at once with `foregroundProgram` and the same `id`; see [Foreground program](#foreground-program). |

### On the forwarding channel (host to guest)

| Message | Fields | Effect |
|---------|--------|--------|
| `connect` | `id`: u32, `port`: u16 from 1 to 65535, `family`: `"ipv4"` or `"ipv6"`, `nonce`: 64 lowercase hexadecimal digits | Connect to the guest's listener on `port` at `127.0.0.1` or `::1`, then dial port 19801 and send `nonce` first; or answer `connectFailed` with the same `id`. |

Signals travel by name because macOS and Linux number several of them differently. The names
are `HUP INT QUIT ILL TRAP ABRT BUS FPE KILL USR1 SEGV USR2 PIPE ALRM TERM CHLD CONT STOP
TSTP TTIN TTOU URG XCPU XFSZ VTALRM PROF WINCH IO SYS`.

### Guest to host

| Message | Fields | Meaning |
|---------|--------|---------|
| `started` | `pid`: i32, optional `workingDirectoryFallback`: string | The process started; its ID in the guest. `workingDirectoryFallback` is present when the request allowed the fallback and the process started in the home directory instead: `shareNotMounted`, `notFound`, `permissionDenied`, `notADirectory`, or `other`. |
| `exited` | `code`: i32 (0 to 255), or `signal`: i32 | The process ended. Exactly one field is present. `signal` is the Linux signal number. The last message of a session. |
| `agentInfo` | `agentVersion`: string, `protocolVersion`: u32, `kernelRelease`: string, `uptimeMilliseconds`: u64, `macShareMounted`: bool, `featuresOff`: [string], `swapActive`: bool | Reply to `info`. `featuresOff` names what `/etc/maw.conf` turned off at this start: `automount`, `interop`, `rosetta`, `browser`. `macShareMounted` is true when the last mount at `/mnt/mac` in `/proc/self/mountinfo` is the virtiofs share `maw-mac`; reading the table looks nothing up in the share. |
| `shutdownAcknowledged` | none | The agent has asked `init` to power off. The VM stops shortly after. |
| `dialedBack` | none | Reply to `dialBack`: the agent has connected to the host and sends the nonce first on that connection. |
| `sampled` | `memoryTotalBytes`: u64, `memoryAvailableBytes`: u64, optional `ipv4Address`: string, `defaultUser`: string | Reply to `sample`; see [Sample](#sample). |
| `clockSet` | `offsetNanoseconds`: i64, the Mac's time less the guest's; `adjusted`: bool | Reply to `setClock`. The agent steps the clock, and `adjusted` is true, when it was more than 25 ms off; after a step it also clears the kernel's frequency correction and remaining offset with `adjtimex`, and a failure of that is only logged. |
| `stopReady` | optional `obstacle`: one of `{"packageLock": {"path": string}}`, with `/var/lib/dpkg/lock-frontend` or `/var/lib/dpkg/lock`; `{"unattendedUpgrade": {}}`; `{"inhibitor": {"who": string, "why": string}}` | Reply to `stopReadiness`: what a stop would interrupt; absent when the guest is not busy. |
| `packagesAudited` | optional `audit`: `count`: int, and `packages`: at most 16 package names | Reply to `packageAudit`: the packages that `dpkg --audit` reports; absent while a package operation runs. A name with other characters than a Debian package name's, or a `count` below the number of names, is a protocol violation. |
| `listeners` | `listeners`: at most 1,024 objects `{"address": "anyIPv4" \| "anyIPv6" \| "loopbackIPv4" \| "loopbackIPv6", "port": u16}`, ports from 1 to 65535, no two alike | On the forwarding channel: the guest's TCP listeners on `0.0.0.0`, `::`, `127.0.0.1`, and `::1`, all of them, once when the channel opens and whenever they change. |
| `connectFailed` | `id`: u32, `reason`: string of at most 256 bytes | On the forwarding channel: `connect` with `id` failed before any dial. The host does not log the reason. |
| `foregroundProgram` | `id`: u32, optional `processGroup`: i32, optional `name`: string | Reply to `foregroundQuery` with its `id`. `processGroup` is present exactly when a program other than the shell is in the foreground; `name` is its leader's command name, absent when the leader has exited. A `name` without `processGroup` is a protocol violation. |
| `error` | `code`: string, `message`: string, optional `hostVersion`, `guestVersion`: u32, optional `user`: string | A request failed, or the agent is closing the connection because of a protocol error. |

Error codes:

| Code | Meaning | Host error |
|------|---------|------------|
| `versionMismatch` | The protocol versions differ. | `guestAgentVersionMismatch` |
| `protocolViolation` | A frame was malformed, oversized, truncated, of an unknown type, or not valid at that point. | `guestAgentFailed` |
| `commandNotFound` | The program is not in PATH, or its path does not exist. | `guestCommandNotFound` (exit status 127 in `debug-boot`) |
| `permissionDenied` | The program cannot be executed. | `guestCommandNotStarted` (126) |
| `spawnFailed` | Another failure to start, such as a missing working directory. | `guestCommandNotStarted` (126) |
| `shutdownFailed` | The agent could not signal `init`. | `guestAgentFailed` |
| `busy` | The agent is serving its maximum of 64 connections. It sends its `version` frame and this error without acting on the request. Also the reply to `forwarding` while another forwarding channel is open, or from an agent that cannot forward, and to `dns` while another DNS channel is open, or from an agent that answers no DNS, as on the initramfs machine. | `guestAgentFailed` |
| `userNotFound` | The requested user, or the default user that `/etc/maw.conf` names, is not in `/etc/passwd`. `user` names it. | `userNotFound` |
| `sampleFailed` | The agent could not read its memory figures for `sample`: `/proc/meminfo` cannot be read, has no `MemTotal` or no `MemAvailable`, or reports more available memory than its total. The message says which. | `guestAgentFailed` |
| `clockFailed` | The time of `setClock` is out of range, or the kernel refused it. | `guestAgentFailed` |
| `readinessFailed` | The agent could not tell whether the guest is busy: a lock, `/proc`, or logind's inhibitors could not be read within 400 ms. The host counts that as busy. | `guestAgentFailed` |
| `auditFailed` | `dpkg --audit` failed or did not end within 30 seconds. | `guestAgentFailed` |
| `dialBackFailed` | The agent could not connect to the host for `dialBack`: no source port below 1024 was free, binding one failed, or the connection failed or did not complete within 2 seconds. The message says which. | `sessionDialBackFailed` |

## Dial-back

`dialBack` asks the agent to open a connection to the host. The design keeps a session's
traffic off connections that the host opens, which stop the machine's vsock traffic while
the host does not read them (see [Flow control and ordering](#flow-control-and-ordering)).

```
host                                    agent
 | version                     version  |          request connection
 | control dialBack{nonce}  ----------> |  bind a source port, connect to 19800
 |  <---------------- control dialedBack|  then closes the request connection
 |
 |  <------------------- dialBackNonce  |          dialed connection
 | version                     version  |
 | control exec/info/shutdown --------> |  as on any new connection
```

1. The agent accepts `dialBack` only as the request of a connection that the host opened:
   the agent's listener closes connections from any other context ID before reading
   (docs/security.md). On a connection that the agent dialed, `dialBack` is a protocol
   violation, and so it is during an exec session.
2. The agent binds a free source port below 1024, counting down from one below the last
   dial's first and around from 1 to 1023, skipping ports in use, and connects to the host's
   port 19800 with a timeout of 2 seconds.
   If no port is free, binding fails for another reason, or the connection fails or times out,
   it replies `error` with code `dialBackFailed` and closes the request connection.
3. Otherwise it queues a `dialBackNonce` frame with the request's nonce as the first frame of
   the dialed connection, replies `dialedBack`, and closes the request connection. It then
   serves the dialed connection like a new one, in the same connection slot: the version
   exchange, then one request.
4. The host's listener on port 19800, one per machine while it runs, refuses at once,
   before reading anything, a connection from a source port of 1024 or above, any connection
   while no session of that machine waits for one, and any connection once as many accepted
   connections have not yet sent their nonce as there are waiting sessions plus 4. Each
   waiting session's own dial therefore finds a place however many sessions open at once, and
   the agent does not retry a refused dial. It reads exactly the 37 bytes of the nonce frame
   from an accepted connection, within 2 seconds, and nothing more, so that the rest is left
   for whoever runs the session. A connection whose frame does not arrive in time, is
   malformed, or carries a nonce that no session waits for is closed (`DialBackGate`).
5. The host draws and registers a session's nonce once its connection to the agent exists,
   just before it sends `dialBack`, so that the time the connect takes does not count. It
   keeps the nonce for 5 seconds from then, and for at most 64 sessions per machine, the
   agent's connection limit. A nonce is used once, compared in constant time, and never
   logged. Refusals go to the machine's console log, at most 5 in 10 seconds.
6. If the agent replies `dialBackFailed`, or replies `dialedBack` but no connection with the
   nonce arrives within the 5 seconds, the session fails with `sessionDialBackFailed` or
   `sessionDialBackMissing`. The host never falls back to running the session on a
   connection that it opened.

## Framed byte streams

A framed byte stream is a connection between the host and the agent that carries one byte
stream in each direction, with the end of each direction inside the stream. Forwarded
connections use it ([Forwarding](#forwarding)); it is meant for any later connection that
carries a program's bytes between the Mac and the guest. `FramedStream`,
`FramedStreamDecoder`, and `ByteRelay` in `Sources/MawProtocol` implement it.

```
host                                            agent
 | streamData ... streamData streamEnd ---> |  the host's direction
 |  <--- streamData ... streamData streamEnd |  the agent's direction
 | close  ---------------------------------> |  once both streamEnd frames have passed
```

1. **Frames.** After whatever the connection starts with (for a forwarded connection, the
   `dialBackNonce` frame), each direction carries only `streamData` frames of 1 to 131,072
   bytes, then one `streamEnd` frame, and nothing after it. Any other frame, size, or byte
   after `streamEnd` is a protocol violation, and the receiver resets the connection.
2. **No half-close.** Neither side calls `shutdown(2)` on the connection while it ends
   normally; only an abort shuts it down, before the reset of its close. Virtualization.framework
   does not carry a guest's half-close once data waits for the host, and discards data that
   the guest has sent when the guest closes after the host has half-closed
   ([decision record 0023](decisions/0023-localhost-forwarding.md), "Correction of
   2026-11-28"). The end of a direction is its `streamEnd` frame. A host that aborts once
   it has begun to write its own `streamEnd` frame sends one zero byte before the shutdown.
   The two writes can run at the same time, so the byte arrives before the frame, inside it,
   or after it. No frame type is 0, and rule 1 allows nothing after `streamEnd`, so each place
   is a protocol violation or leaves a frame incomplete, and the agent reads the abort as a
   reset, never as the host's close, even when it already waits for that close. The byte
   always has room: the host writes its `streamEnd` frame only once the connection is
   writable, which on a Unix socket means that its send low-water mark is free (2,048 bytes
   on macOS; the host raises a lower mark to 6), and it writes nothing after the frame but
   this byte.
3. **The host closes first.** The host closes the connection once it has sent its
   `streamEnd` and received the agent's. The agent never closes first while both ends have
   not passed, except on an error; once they have, it waits for the host's close.
4. **The agent's wait is bounded by progress, not by time.** The wait starts once both ends
   have passed and the agent's `streamEnd` frame is written in full; a write that the host
   holds back does not count. While it waits, the agent reads its send queue on the
   connection (`SIOCOUTQ`) about once a second. Only time in which the queue did not shrink
   counts; after 120 seconds of it (`AgentProtocol.streamCloseWaitLimit`), the agent closes
   the connection itself, logs one line without addresses or data, and counts it. A host that
   never closes therefore costs the guest nothing after that. The queue empties while up to
   about 0.5 MiB can still wait on the Mac's side (Virtualization.framework's buffer, the
   daemon's, and the Mac's TCP buffers), which the agent cannot see: a reader on the Mac that
   does not take that rest within 120 seconds after the queue empties, however steadily it
   reads, finds the connection closed by the agent first. Where the queue cannot be read at
   all, time alone counts, and the log line says so.
   Whether it then still receives the rest was not measured ([docs/known-limitations.md](known-limitations.md)).
5. **An early end is a failure.** A connection that ends before its `streamEnd` frame, or
   while the agent still sends, has lost data: the receiver resets whatever it relays the
   stream to, so that the loss shows as an error rather than a complete end.

## Forwarding

`forwarding` makes a connection the machine's forwarding channel, which carries `localhost`
forwarding ([decision record 0023](decisions/0023-localhost-forwarding.md)). The host sends it
as the request of a connection that the agent dialed, so that the host's reading never stalls
the machine's vsock device; on a connection that the host opened it is a protocol violation.

```
host                                            agent
 | (dialed connection) version    version  |
 | control forwarding  ------------------> |
 |  <-------------- control listeners[...] |  at once, then whenever they change
 | control connect{id,port,family,nonce} -> |  connect to the guest's listener;
 |                                          |  then dial port 19801:
 |  <---------------------- dialBackNonce   |      (new connection) nonce, then a
 |                                          |      framed byte stream
 |  <------------ control connectFailed{id} |  or, when connecting failed
```

1. **One channel.** The agent serves one forwarding channel at a time and answers a second with
   `error` (`busy`). The channel does not count against the agent's 64 connections: sessions
   keep all of them. The channel lasts until either side closes it. The host reads it at all
   times; the agent closes it if more than 1 MiB of its output waits.
2. **Listeners.** The agent lists the guest's listening TCP sockets with netlink `sock_diag`
   every 250 ms (`AgentProtocol.listenerScanInterval`), and sends `listeners` with all of them
   when the set differs from the last one sent. It keeps sockets on `0.0.0.0`, `::`,
   `127.0.0.1`, and `::1` only; `127.0.0.53`, `127.0.0.54`, other addresses, and the agent's own
   sockets are left out. Beyond 1,024 listeners (`AgentProtocol.maximumListeners`), it sends
   the first 1,024 in port order and logs that the rest were left out. If a scan fails, the
   agent keeps the last set, sends an empty one if it has sent none, and logs the failure once;
   once scans have failed for 1 second, it sends an empty set, so that the host releases the
   ports, and the next scan that succeeds reports them anew.
3. **Connections.** For `connect`, the agent connects to `127.0.0.1` (`ipv4`) or `::1` (`ipv6`)
   on `port`, within 2 seconds, then dials the host's port 19801 as for `dialBack` (the highest
   free source port below 1024, within 2 seconds), sends a `dialBackNonce` frame with the
   request's nonce, and relays the guest's connection as a framed byte stream from then on
   ([Framed byte streams](#framed-byte-streams)): `streamData` frames carry the bytes, the end
   of a TCP stream becomes `streamEnd`, and `streamEnd` becomes `shutdown(SHUT_WR)` on the TCP
   connection on the other side. An error, invalid stream bytes, or an early end resets both
   TCP connections. If either step fails, the agent closes what it opened and sends
   `connectFailed` with the request's `id`. It holds at most 256 forwarded connections
   (`AgentProtocol.maximumForwardedConnections`); a `connect` beyond them fails at once.
4. **The host's port 19801** has a gate of its own, with the same checks as port 19800
   ([Dial-back](#dial-back), item 4): a source port below 1024, a nonce that a waiting
   connection registered, valid for 5 seconds, used once, and compared in constant time.
5. **Clipboard and open.** A `macStart` whose `program` is `{"clipboard": "copy"}`,
   `{"clipboard": "paste"}`, or `{"open": <target>}` starts no Mac program: the host carries it
   out itself ([decision record 0026](decisions/0026-clipboard-and-open.md)). It has no
   `terminal` and no `sharedOutput`. A copy has one stream, `input`; a paste one, `output`; an
   open none, so that `macAccepted` carries no nonce and `macStreams` a count of 0 without
   descriptors. The host sends no `macStarted` or `macStopped` for it: it ends with
   `macExited` and code 0, or with `macRefused`, which may then follow `macAccepted`. The
   client forwards no signal and no window size for it. An open's target is a URL or an
   absolute path under `/mnt/mac`.
6. **Any other message** on the channel, in either direction, is a protocol violation, and
   closes it.

## DNS

`dns` makes a connection the machine's DNS channel, which carries the guest's DNS queries to
the host and their answers back ([decision record 0024](decisions/0024-dns-through-the-mac.md)).
As for `forwarding`, the host sends it as the request of a connection that the agent dialed.

```
host                                            agent
 | (dialed connection) version    version  |
 | control dns  -------------------------> |
 |  <----------------- dnsQuery{tag,query} |  a query from the guest's resolver
 | dnsAnswer{tag,response} --------------> |  the response, sent to that resolver
```

1. **One channel.** The agent serves one DNS channel at a time and answers a second with
   `error` (`busy`); an agent that answers no DNS, as on the initramfs machine, answers `busy`
   too. The channel does not count against the agent's 64 connections. It lasts until either
   side closes it; the host opens another 1 second after one ends.
2. **The agent's server.** In a distribution, the agent creates the dummy link `maw-dns`
   (`AgentProtocol.dnsLink`) at its start, adds `169.254.77.53/32` (`AgentProtocol.dnsAddress`)
   to it, and answers DNS there, on UDP and TCP port 53, before any channel is open. A query
   that arrives while no channel is open waits for one for up to 500 ms, at most 64 queries,
   and is then answered SERVFAIL.
3. **Queries.** The agent parses each query (`DNSQuery`) and answers itself what it does not
   pass on: FORMERR to a malformed query or one larger than 512 bytes, NOTIMP to an opcode,
   class, or type other than A, AAAA, CNAME, MX, TXT, SRV, and PTR, REFUSED to `.local` and
   the link-local reverse zones and beyond 128 queries in flight
   (`AgentProtocol.maximumDNSQueriesInFlight`), and nothing to a message shorter than 12
   bytes or a response. It sends the rest as `dnsQuery`, re-encoded with one question and the
   EDNS payload size, under a tag of its own. A query repeated over UDP from the same source
   with the same ID while the first is in flight is sent once.
4. **Answers.** The host answers every `dnsQuery` with one `dnsAnswer` with the same tag; it
   checks each query again and answers FORMERR, NOTIMP, REFUSED, or SERVFAIL where the agent
   would. The agent sends the response to the query's source: over UDP, a response larger than
   the query's EDNS payload size, within 512 to 4,096 bytes, or 512 bytes without EDNS, is
   replaced by the question alone with the TC bit, so that the resolver asks again over TCP.
   A response whose ID is not the query's is answered SERVFAIL. A query not answered within
   5 seconds, and every query in flight when the channel ends, is answered SERVFAIL.
5. **Any other frame** on the channel, in either direction, is a protocol violation, and closes
   it.

## Interop

`interop` makes a connection the machine's interop channel, which carries requests to run
programs on the Mac ([decision record 0025](decisions/0025-mac-commands.md); its security in
[docs/security.md](security.md), "Mac programs from Linux"). As for `dns`, the host sends it as
the request of a connection that the agent dialed; the agent serves one channel at a time, and
answers a second, or answers from an agent that runs no Mac programs, with `error` (`busy`).

```
client        agent                                        host
 | macStart --> |  checks the caller first                    |
 |              | ---------------- macStart{id,caller,user} -> |  decides
 |              | <------------------- macAccepted{id,nonces}  |  or macRefused{id,refusal}
 |              |  dials 19802 once per nonce, nonce first     |
 | <- macStreams{count} + descriptors                          |
 |              | <------------------------ macStarted{id}     |
 | macSignal, macResize -->  ----> macSignal{id}, macResize{id} |
 |              | <------------------ macExited{id,code|signal}|
 |  (ends)      | --------------------------- macEnd{id}       |  when the client ends first
```

1. **The guest's socket.** The client, the agent's binary run as `mac` or as
   `/run/maw/mac-exec`, connects to `/run/maw/interop.sock` (`AgentProtocol.interopSocketPath`).
   The agent checks the caller as soon as it accepts the connection, before it reads a byte
   (decision record 0025, decision 7), and refuses at once with `macRefused`. An admitted client
   sends one `macStart` frame within 2 seconds (`AgentProtocol.interopRequestTimeout`), with `id`
   0 and without `caller` and `user`; at most 64 clients are served at once
   (`AgentProtocol.maximumInteropClients`). The agent waits up to 1 second for the channel
   (`AgentProtocol.interopChannelWait`), then refuses with `unreachable`. Both ends of the socket
   are the same binary; its frames are this protocol's.
2. **Requests.** The agent gives each request an `id` of its own, sets `caller` (`root` or
   `defaultUser`) and `user` (the guest user ID), and sends it on the channel. The host answers
   with `macAccepted`, one nonce per stream, or `macRefused`. It may also refuse a request that it
   has accepted, before `macStarted` or, for a clipboard or open request, at any time before its
   end: with `switchedOff`, for example, when interop is switched off meanwhile. The client ends
   on a refusal, whatever its streams still carry.
3. **Streams.** `MacStart.streams` lists the connections: in terminal mode `terminal`, and
   `error` unless standard error is the terminal too; in pipe mode `input`, `output`, and
   `error` unless `sharedOutput`. For each nonce, in that order, the agent dials 19802 as for
   `dialBack` (a source port below 1024, within 2 seconds), again up to four times if `connect`
   fails with ECONNRESET, and sends a `dialBackNonce` frame; the connection is then a
   [framed byte stream](#framed-byte-streams), whose unused direction carries only its
   `streamEnd`. Port 19802 has a gate of its own, with the checks of
   [Dial-back](#dial-back), item 4. The agent hands the connections to the client in one
   `macStreams` frame, with the descriptors (`SCM_RIGHTS`), and keeps no copy. It holds
   `macStarted`, `macStopped`, and `macExited` for a client until that frame has gone, so that
   the client relays the output of a program that ends at once.
4. **The program.** `macStarted` follows the spawn, `macExited` the end of the program's output,
   or 250 ms after its exit if a descendant keeps the output open. The output's end is the
   host's `streamEnd` on each output stream. If a descendant keeps a pipe open, the host sends
   that end once it has ended the program's process group (and, after the switch, a shell's job)
   and delivered what the pipe then holds: a client that waits for each output's end does not wait
   for the descendant
   ([0025](decisions/0025-mac-commands.md), "Correction of 2026-12-25"). That end comes after
   `macExited` when the program ended by itself; when the host ended it, as when interop is
   switched off, the two can come in either order. In terminal mode the
   client ends the stream's other
   direction, the terminal's input, only after `macExited`, and the host drops input that
   arrives after the program has closed the terminal. A client whose program ended by a signal
   ends itself by that signal, without a core file. A client whose output did not reach Linux in
   full ends by SIGPIPE when its reader has gone, and otherwise names the stream on standard
   error and ends with status 255 (`pbpaste`: 1), or with the program's own status or signal
   when the program failed; a SIGPIPE that the client's reset of the stream caused is no failure
   of the program's ([0025](decisions/0025-mac-commands.md), "Correction of 2026-12-19"). One
   whose program stopped (`macStopped`) stops itself by SIGTSTP until it continues. A spawn that
   fails is `macRefused` with `notFound` or `notExecutable` and the Mac's reason. The client's
   signals and window sizes travel as `macSignal` and `macResize`; when the client's connection
   ends before `macExited`, the agent sends `macEnd`, and the host ends the program. A client
   that sends, after its request, a frame that cannot be decoded, any other message, or more
   than 64 KiB that do not complete a frame (`InteropServer.maximumBufferedAfterRequest`) is
   ended in the same way: the agent sends `macEnd`, unless the program has already ended, and
   closes its connection. A client that receives a frame that cannot be decoded, or a message
   that the agent does not send, reports that the agent broke the protocol and ends with status
   255. When the channel ends, the agent refuses the requests that have not started with
   `unreachable` and closes the other clients' connections, and the host ends every program of
   the machine.
5. **Any other message** on the channel, in either direction, is a protocol violation, and
   closes it.

| Message | Direction | Fields |
|---------|-----------|--------|
| `macStart` | client to agent, agent to host | `id`: u32; `caller`: `"root"` or `"defaultUser"`, and `user`: u32, from the agent only; `program`: `{"named": string}`, `{"shared": string}`, a path under `/mnt/mac`, `{"clipboard": "copy" or "paste"}`, or `{"open": string}`; `arguments`: [string], at least `argv[0]`; `environment`: {string: string}, the variables that `MAWENV` names; `workingDirectory`: absolute string; optional `terminal`: `{"rows", "columns": u16 from 1, "type": string?, "standardError": bool}`; optional `sharedOutput`: true |
| `macAccepted` | host to agent | `id`, `nonces`: 0 to 3 of 64 lowercase hexadecimal digits |
| `macRefused` | host to agent, agent to client | `id`, `refusal`: a code of `MacRefusal`, optional `reason`: at most 256 bytes, the Mac's `strerror`, Launch Services' reason for `openFailed`, or an `OpenRefusedKind` for `openTypeRefused` |
| `macStreams` | agent to client | `count`: 0 to 3, with as many descriptors |
| `macStarted` | host to agent, agent to client | `id` |
| `macStopped` | host to agent, agent to client | `id` |
| `macExited` | host to agent, agent to client | `id`, and `code`: i32, or `signal`: a signal name; a Mac signal without a name arrives as the code 128 plus its Mac number |
| `macSignal` | client to agent, agent to host | `id`, `name`: a signal name |
| `macResize` | client to agent, agent to host | `id`, `rows`, `columns`: u16 from 1 |
| `macEnd` | agent to host | `id` |

The refusal codes are `switchedOff`, `switchedOffInGuest`, `userNotAllowed`, `otherNamespace`, `unreachable`,
`machineStopping`, `tooManyPrograms`, `tooManyStarts`, `busy`, `argumentsTooLarge`, `notUTF8`,
`invalidEnvironment`, `notShared`, `notFound` (status 127), `notExecutable`, and `invalidRequest`
(status 126); the client words each message itself. The clipboard and open requests add
`sessionLocked`, `notOnConsole`, `clipboardConcealed`, `clipboardTooLarge`, `clipboardNotUTF8`,
`clipboardUnavailable`, `openSchemeRefused`, `openTypeRefused`, `openOutsideHome`,
`openNotFound`, and `openFailed`, whose statuses are those of `pbcopy`, `pbpaste`, and
`xdg-open` (decision record 0026, decision 6). The kinds of `openTypeRefused` are `executable`,
`bundle`, `terminalFile`, `installer`, `diskImage`, `locationFile`, `profile`, `shortcut`,
`walletPass`, `certificate`, `font`, `calendar`, `contact`, `book`, and `special`. The limits
are in decision records 0025 and 0026, "Limits".

## Sample

`sample` asks for the figures of the guest that only the guest knows, for the daemon's
distribution figures ([decision record 0020](decisions/0020-distribution-figures.md)). It is
sent on a connection that the host opens, as `info` is, and needs no session.

```json
host to guest:  {"sample":{}}
guest to host:  {"sampled":{"defaultUser":"ayse","ipv4Address":"192.168.64.3","memoryAvailableBytes":1984000000,"memoryTotalBytes":2093694976}}
```

- **Memory.** `memoryTotalBytes` and `memoryAvailableBytes` are `MemTotal` and `MemAvailable`
  from `/proc/meminfo`, converted from kB (KiB) to bytes. Memory in use is their difference,
  which `free` in Ubuntu 24.04 reports as used. If either line is missing, the agent replies
  `error` with code `sampleFailed` and does not invent a value.
- **Address.** The agent reads `/proc/net/route`, takes the default route (destination and
  mask 0, flag `RTF_UP`) with the lowest metric, and replies with the first IPv4 address of its
  interface, from `getifaddrs`. Without a default route, or without an IPv4 address on its
  interface, `ipv4Address` is absent.
- **Default user.** `defaultUser` is the user that a session without `user` runs as: `[user]
  default` of `/etc/maw.conf`, or `root`. The host shows it only if it is a valid user name.
- The agent reads these files and calls `getifaddrs` on the connection's thread. It starts
  no process.
- **The host decodes the reply strictly.** Both memory fields and `defaultUser` are required, the available
  memory must not exceed the total, and `ipv4Address`, if present, must be four decimal
  numbers from 0 to 255 separated by dots. Anything else is a protocol violation of that
  connection. The host shows these values only, never logs them, and treats a failed sample
  as figures that are not known (docs/daemon.md).

## Exec sessions

```
host                                   agent
 | version                    version  |
 | control exec  ------------------->  |  spawn
 |  <-----------------  control started|
 | stdin, control stdinEOF/signal/      |
 |   resize  ------------------------> |
 |  <---------------------- stdout,     |
 |                stderr, stdinConsumed |
 |  <------------------ control exited |  then closes
```

- **Pipe mode** (`terminal` absent): the process gets three pipes and leads a new process
  group.
- **Terminal mode** (`terminal` present): the agent opens a pseudo-terminal with the given
  size. The process leads a new session whose controlling terminal it is (`setsid`,
  `TIOCSCTTY`). Standard input, output, and error are the terminal, so all output arrives in
  `stdout` frames.
- **User**: the request's `user`, or `[user] default` in the guest's `/etc/maw.conf`, or root.
  The agent reads the account from `/etc/passwd` and its supplementary groups from
  `/etc/group`. Unless the account is the agent's own (root), the child process sets the
  groups, the group ID, and the user ID, in that order, before it changes to the working
  directory and executes the program.
- **Program**:
  - `argv`: run as given. An `argv[0]` without `/` is searched for in the session's PATH, in
    order, as `execvp` does.
  - `shellCommand`: run by the user's shell from `/etc/passwd` (`/bin/sh` if it names none),
    as `<shell> -c <command>`.
  - `loginShell`: the user's shell as a login shell. Under systemd, the agent starts it through
    `runuser -l <user>`, whose PAM stack includes `pam_systemd`, so that `systemd-logind`
    registers the session and `XDG_RUNTIME_DIR` and `systemctl --user` work. Right after boot it
    first waits up to 2 seconds for the system bus's socket. With a `workingDirectory`, runuser
    runs the agent (`/run/maw/maw-agent login-shell`) as its shell helper, which enters the
    directory as the user, reports the result to the agent on descriptor 3, closes it, and
    executes the user's shell; the agent sends `started` once the report has come, at most
    5 seconds after the start, or answers with `error` (`spawnFailed`) if the helper could not
    enter a directory without the fallback, if runuser ended before the report, or if the
    report did not come in time. Without systemd, or without `/run/maw/maw-agent`, the agent
    starts the shell itself, with `-<shell name>` as `argv[0]`.
- **Environment**: the process does not inherit the agent's environment. It gets a login
  environment, as ssh builds one, with the request's `environment` applied on top:

  | Variable | Value |
  |----------|-------|
  | `HOME`, `SHELL` | from `/etc/passwd` |
  | `USER`, `LOGNAME` | the user's name |
  | `PATH` | `ENV_SUPATH` for root and `ENV_PATH` for other users, from `/etc/login.defs`, as `su -l` and `runuser -l` use them |
  | `LANG` | the request's `locale` if the guest has it (in `/usr/lib/locale`), and `C.UTF-8` otherwise |
  | `XDG_RUNTIME_DIR` | `/run/user/<uid>`, if it exists |

  `maw` adds `TERM` from the host, or `xterm-256color` in terminal mode.
- **Working directory**: the request's `workingDirectory`, with `~` expanded, or the user's
  home directory, or `/` if the home directory does not exist. The process enters it as the
  user. If it cannot, it fails with `spawnFailed`, unless `fallsBackToHome` is set: then it
  starts in the home directory, and `started` carries the reason. While the share is not
  mounted, as `/proc/self/mountinfo` shows, a directory under `/mnt/mac`, `/mnt/mac` itself
  included, falls back with `shareNotMounted` before the process starts, without being
  entered: the empty mount point would otherwise be. A mount table that cannot be read leaves
  the directory to the spawn.
- **Login shells in a working directory** start through the shell helper only when the
  directory and the account's shell are absolute; otherwise the agent starts the shell itself,
  without a logind session. A relative directory, which `maw` never sends, is resolved
  against `/`, the agent's directory, for every program.
- **Descriptors**: the process gets standard input, output, and error, and no other descriptor
  of the agent's; the shell helper's descriptor 3 is closed before the user's shell starts.
- **PATH** always includes `/usr/local/bin`, where `mawpath` is linked.
- **Signals**: the process starts with default dispositions and an empty signal mask, even
  though the agent ignores SIGPIPE.
- **End of the session**: the agent sends `exited` once the process has been reaped and its
  output has reached end-of-file, or 250 ms after the exit if a descendant keeps the output
  open. It then closes the connection. The host must read until `exited` even after a write
  fails, because the agent may already have closed its side. A write to a closed connection
  fails with EPIPE or ECONNRESET, or on macOS with ENOTCONN when it races the close; the host
  treats all three as the agent having closed its side. On macOS, a socket whose peer has
  already closed refuses `SO_NOSIGPIPE` and `F_SETNOSIGPIPE`, and unless it suppressed SIGPIPE
  before the close, a write to it raises SIGPIPE, which ends a process that does not ignore
  the signal, as the terminal app will not. A host connection made from such a socket never
  writes to it, treats it as closed in the same way, and still reads what the agent sent, such
  as its version and an error. `mawd`, the agent, and `maw` while it runs a session or an
  installation ignore SIGPIPE in any case.
- **Exit status**: as in ssh, the status is the exit code, or 128 plus the signal number if a
  signal ended the process. SIGINT gives 130.
- **Host disconnect**: if the host closes the connection before `exited`, the agent sends
  SIGHUP to the process (the foreground process group in terminal mode), as sshd does, and
  SIGKILL two seconds later if it is still running. `GuestProcess.hangUp()` closes the
  connection in this way, for a client that ends a session as closing a terminal window ends
  an ssh session.

## Foreground program

`foregroundQuery` asks which program runs in the foreground of an exec session's terminal, so
that a client can ask before it closes a session in which a program other than the shell runs.
The host sends it only when it needs the answer, so an idle session carries no extra traffic.
Either message outside an exec session is a protocol violation, and so is `foregroundProgram`
from the host or `foregroundQuery` from the agent.

```json
host to guest:  {"foregroundQuery":{"id":7}}
guest to host:  {"foregroundProgram":{"id":7}}                                    none
                {"foregroundProgram":{"id":7,"name":"sleep","processGroup":812}}  a program
                {"foregroundProgram":{"id":7,"processGroup":812}}                 its leader has exited
```

The agent answers as follows:

- **None** in pipe mode, and once the process has exited.
- Otherwise the foreground process group is `tcgetpgrp` on the pseudo-terminal's primary
  side. If there is none, the answer is none.
- **The shell is in the foreground**, and the answer is none, when the group's leader is the
  shell. That is the process the agent started, for a session that the agent starts directly,
  including a command's own program. For a login shell started through `runuser -l`, it is a
  child of the process the agent started, because the shell makes a process group of its own;
  while `runuser` itself leads the foreground group, the answer is none as well.
- **An `exec`'d shell**: for a login shell, if the shell's process has a command name other
  than the basename of the account's shell (truncated to 15 bytes), the shell has run `exec`,
  and the answer is that program, so that `exec vim` is reported. Sessions that are not login
  shells skip this check.
- **Another group** is a program. Its `name` is the leader's `/proc/<pgid>/comm`: what `ps` and
  `top` show, at most 15 bytes (`TASK_COMM_LEN`). If `/proc/<pgid>` does not exist, or the state
  in `/proc/<pgid>/stat` is `Z`, the leader has exited, as it may have in a pipeline, and the
  answer is a program without a name. `stat` is parsed from its last `)`, because a command name
  may contain spaces and parentheses.

The host (`GuestProcess.foregroundProgram(within:)`) counts `id` from 1. It ignores a reply
whose query it stopped waiting for, and treats a reply to a query that it has not sent as a
protocol violation. The name comes from the guest: before anything shows it, the host replaces
control and format characters with U+FFFD and keeps at most 64 bytes of it. Once the session
has ended, the host answers none without asking.

## Flow control and ordering

Neither side buffers without bound, and a control message never waits behind input that the
process does not read. [Decision record 0016](decisions/0016-input-window.md) explains the
design and the alternatives.

- **The input window.** The host never has more than **1 MiB** (`AgentProtocol.inputWindow`)
  of `stdin` payload outstanding: sent, and not yet returned by a `stdinConsumed` frame. The
  agent sends one once it has written to the process, or discarded, at least 256 KiB since the
  last (input that arrives after `stdinEOF`, or after the process has closed its standard
  input, is discarded). The input waiting in the agent is therefore never more than the
  window, plus the terminal's end-of-file character, and the agent reads the connection at all
  times. Input beyond the window is a protocol violation, and so is a `stdinConsumed` frame
  that returns more than is outstanding.
- **Order.** `stdin` frames and `stdinEOF` arrive in the order the host queued them. `signal`,
  `resize`, and `foregroundQuery` overtake the input that the host has not sent yet, and the
  agent acts on them as they arrive. A signal therefore reaches the process however much input waits for it, for
  example Ctrl-C in `yes | maw -e sleep 1000`. The host queues each signal once, as a process's
  pending signals are, only the latest window size, and at most one `foregroundQuery` that it
  has not sent yet, whose answer every caller that asked meanwhile shares.
- **Input on the host.** `GuestProcess.write` blocks its caller while 256 KiB of input is
  queued and not yet sent.
- **Output.** The agent reads the process's output only while less than 64 KiB waits to be
  sent. When the host stops reading, the process's writes block, and only they: a session
  runs on a connection that the agent dialed, and the machine's other connections, new
  sessions, and the console go on working (see the next item). The host hands output to its
  output handler on a thread of its own, and stops reading the connection while 256 KiB
  (`GuestProcess.outputLimit`) waits for the handler. The thread that sends never waits for
  the handler, so a signal or a window size is sent, and arrives, while a write to the Mac's
  standard output blocks, for example SIGINT sent to `maw -e yes` while nobody reads its
  standard output.
- **A full host-opened connection would stop the machine's vsock traffic.** This is why no
  session runs on a connection that the host opens
  ([decision record 0017](decisions/0017-dial-back-for-sessions.md)). On such a connection
  (`VZVirtioSocketDevice.connect(toPort:)`), Virtualization.framework's vsock device writes the
  guest's data to the host's socket on one serial queue, and once the host stops reading the
  connection and its socket is full, the device blocks in that write. Until the host reads
  again, no vsock connection of the machine carries data in either direction, no new
  connection opens, and the console may stop as well. A sample of the machine's process
  showed the queue `com.apple.virtualization.virtio.vsock-device:0` in `writev` for 3 s out
  of 3 s. The host's descriptor is one end of a Unix stream socket pair whose other end the
  machine's process holds, and the device blocks once 8192 bytes wait in it: the default send
  buffer of a Unix stream socket (`net.local.stream.sendspace`), with a low-water mark of 2048
  bytes, so it may block from 6145 bytes on. `SO_RCVBUF` on the host's descriptor is accepted
  but does not change this, in the daemon and in a process that the descriptor was handed to
  alike (`scripts/measure-vsock-buffer.sh`). The host's own connections therefore carry only
  `info`, `sample`, `shutdown`, and `dialBack`, whose replies are a few hundred bytes at most,
  and the host reads each reply in full at once and then closes the connection; it never hands such a
  connection to a client. On a connection that the guest opens to a `VZVirtioSocketListener`,
  the host's socket fills in the same way, but only the guest's writer blocks, after 256 KiB;
  the machine's other connections, new connections in both directions, and the console go on
  working, also through a 60-second stall and while the process holding the descriptor is
  stopped (`scripts/measure-vsock-buffer.sh --guest-initiated`). Apple documents neither
  behavior; it was measured on macOS 27.0.1.
- A receiver holds at most one maximal frame plus one read in its buffer.

In terminal mode, Ctrl-C typed on the Mac is a byte of input, as in ssh: the guest's terminal
turns it into SIGINT when it reads it, after the input queued before it.

## Robustness

- A malformed, truncated, or oversized frame, an unknown type, a message out of place, or a
  silent peer closes that connection only. The agent sends an `error` with code
  `protocolViolation` when the connection can still carry it, kills the session's process
  group, and reaps the process. Other connections are unaffected.
- The agent's unit tests send 10,000 random frames over about 950 connections and check that
  each connection is closed and that the agent still serves new ones.
- A forwarded connection carries no frames after its nonce: a malformed byte stream there is
  the application's, and neither side reads it.

## Readiness

When the agent is listening, it writes `maw-agent ready <version>` to the console (`hvc0`).
Hosts do not depend on that line: `mawd` retries the connection until the agent answers
`info`, and reports `boot: agent ready after <n> ms`.

## Shutdown

The host's `VirtualMachine.stop(within:)` has one limit for the whole stop: 100 seconds for a
distribution and 10 for the initramfs machine. It

1. sends the agent's `shutdown` request, with 1 second for the connection and 2 for the reply;
2. if the agent does not answer or refuses, presses the guest's power key with
   Virtualization.framework's `requestStop()`, which systemd-logind answers with an orderly
   power-off;
3. stops the VM by force once the limit has passed.

The console log records the result: `shutdown: clean after <n> ms via the guest agent`,
`via a stop request`, or `shutdown: forced after <n> ms`, and why the agent was not used. In the guest, `shutdown` makes the agent send SIGUSR2 to `init`
(see `docs/decisions/0005-init-supervises-the-agent.md`).

## Versioning

- `ProtocolVersion.current` is the version both sides send. Any change to the control
  messages, their fields, their meaning, or the frame types increments it, including
  additions. Both sides of a connection always come from builds of the same version, so there
  is no negotiation and no compatibility code.
- The `version` frame (type `0x01`, a 4-byte big-endian payload) and the frame header never
  change, so that any two versions can detect a mismatch and report it.
- The guest files record the agent's sha256 in `manifest.json` (`initramfs.agent.sha256`).
