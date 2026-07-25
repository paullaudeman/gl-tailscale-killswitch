# gl-tailscale-killswitch

Automatic leak protection for GL.iNet routers whose egress path is a **Tailscale exit node**.

Nothing polls. Nothing runs in the background. Install it once and forget it.

## The problem

GL.iNet ships a kill switch called **"Block Non-VPN Traffic"**. It is wired to their VPN client, `wgclient` for WireGuard or the OpenVPN equivalent. It has no idea Tailscale exists.

So if your egress is a Tailscale exit node, you have a routing policy but no failure policy:

```
        traffic from a LAN client
                   |
                   v
     +---------------------------+
     |  is tailscaled healthy?   |
     +-------------+-------------+
          yes      |      no
        +----------+----------+
        v                     v
   exit node            *** falls through to the local WAN ***
   (what you want)      (the network you were avoiding)
```

That second branch is silent. No error, no prompt, nothing you would notice while browsing. Your real address is simply exposed from that moment on.

GL.iNet are aware. From their forum, staff member bruce on 3 Mar 2025:

> "We have no plans to add KillSwitch functionality to Tailscale for the time being. Sorry. But I will collect it to the PM."

and on 8 May 2025:

> "Tailscale does not have strict Killswitch feature, and cannot be worked as a VPN, it cannot guarantee that DNS leak will not occur."

### What they did build, and why it does not reach Tailscale

This is worth stating precisely, because "GL.iNet ignores leaks" would be wrong. On firmware **4.9** they ship a real leak-prevention subsystem, including DNS:

```
/lib/functions/vpn_func/global_leak_drop.sh     set_global_killswitch_dns_rule()
/usr/bin/dns_mark_ctl.lua
/usr/share/nftables.d/ruleset-post/tcp_dns_leak_drop.nft
```

`global_leak_drop.sh` installs firewall rules that drop unmarked DNS, covering UDP 53, AdGuard on 3053, and TCP DNS separately via nftables:

```
proto     = udp
dest_port = 53
mark      = !<nonevpn_mark>/<vpn_mark_mask>
target    = DROP
```

It is competent work. It is also **built entirely around their own VPN clients**, and two observations show why it cannot help you here:

| Observed | Consequence |
|---|---|
| `nonevpn_mark = 0x8000`, `vpn_mark_mask = 0xf000` | Tailscale's own fwmark is `0x80000/0xff0000`. Different bit ranges, no overlap |
| Zero references to `tailscale` anywhere in `/lib/functions/vpn_func/` | The subsystem is written for `wgclient` and OpenVPN, exactly as the forum reply says |
| None of these files exist on firmware **4.5.x** | Verified absent on a Slate Plus running 4.5.22. Older travel routers get nothing at all |

So the accurate claim is not that GL.iNet ignore leaks. It is that they built leak protection for their own VPN clients, on a mark scheme that does not intersect Tailscale's, and shipped none of it to 4.5.x firmware.

## The design, and why there is no watchdog

**The blocking rule is passive.** It sits at priority 5279, below the rules `tailscaled` installs at 5210 to 5270, and only becomes the matching rule when those disappear:

```
prio   rule                                   owner
----   ------------------------------------   ---------
0      from all lookup local                  kernel       <- LAN-to-router handled here
5210   from all lookup 254  (fwmark)          tailscaled
5230   from all lookup 253                    tailscaled
5250   from all type unreachable (fwmark)     tailscaled
5270   from all lookup 52                     tailscaled   <- exit node lives here
5279   from all iif br-lan unreachable        us           <- the block
32766  from all lookup main                   kernel       <- the leak being cut off
```

**The block matches on ingress interface, not source subnet.** That single choice removes most of the ways this could go wrong:

| | matching `from <subnet>` | matching `iif br-lan` |
|---|---|---|
| Router's replies to its own clients | match the block, so a companion allow rule is needed to avoid losing SSH | locally generated packets have **no `iif`** and can never match |
| Lockout if the pair gets half-applied | real, and needs locking and careful ordering | **cannot happen, there is no pair** |
| Client with a static IP outside the DHCP range | escapes the block | **caught, the source address is never consulted** |
| Renumbering the LAN | rules go stale and must be rebuilt | **nothing to rebuild, no subnet is named** |
| Same-subnet client to client | n/a | switched by the bridge, never routed, unaffected |

LAN-to-router traffic (SSH, the admin UI, DNS queries) is destined for a local address, so it matches the `local` table at priority 0, thousands of slots before the block.

While Tailscale is healthy its rule at 5270 matches first and traffic reaches the exit node. Rule 5279 never fires.

When `tailscaled` exits it **removes its own rules**. 5279 becomes the first match and traffic hits an unreachable route instead of falling through to `main`.

**So a crashed daemon needs no detection.** The rule is already in place and starts blocking the instant Tailscale stops routing, with zero latency and nothing observing it. A poll loop would only add a window in which the leak is real but unnoticed.

That leaves *intent* as the only thing to track. Intent has two sources, and the second one is not optional:

```
tailscale.settings.enabled        uci: is Tailscale on at all
ExitNodeID (tailscaled prefs)     which node, when the daemon is alive
/etc/gl-ts-killswitch.intent      the last known answer, when it is not
```

An earlier version read the exit node from `tailscale.settings.exit_node_ip` and deleted the cache as redundant, on the reasoning that uci is already a file on disk. **That key does not exist on every firmware.** It is absent on a Slate Plus running 4.5.19, which meant `desired_state` fell through to a lookup requiring a live daemon, returned `open` the moment `tailscaled` died, and the next event removed the rules. The kill switch disarmed itself at exactly the moment it was needed.

So the cache is load bearing: it is the only thing that can answer once the daemon is gone. Do not remove it again.

| Trigger | Fires on |
|---|---|
| `procd_add_reload_trigger "tailscale"` | Tailscale settings changing |
| `procd_add_reload_trigger "firewall"` | a firewall reload, which flushes the DNS rules |
| `hotplug.d/iface` at 99 | `ifup` and `ifupdate`, when netifd has just flushed routing rules |
| init at START=99 | boot |

Note the first trigger is **unverified**: procd reload triggers respond to `reload_config` / ubus `config.change`, not to a bare `uci commit`, and whether GL's proprietary UI calls it is untested. If it does not, intent changes take effect at the next interface event instead of immediately.

**Why routing rather than iptables.** A netfilter rule has to sit below the near-universal `conntrack ESTABLISHED,RELATED -j ACCEPT`, so every connection opened before the tunnel dropped keeps flowing out of the WAN. Routing rules are evaluated per packet with no notion of connection state, so established flows die with everything else.

## DNS

The routing rule cannot cover DNS on its own. Clients resolve against the router, and GL's `dns_over_lan` redirect forces them to even if they configured something else. A query aimed at the router is destined for a **local address**, so it matches the `local` table at priority 0 and never reaches the block. Left alone, content is stopped while every domain you look up still crosses the untrusted link.

### ⚠️ What this does to your DNS, which you should decide about before installing

While protected, **every client DNS query is redirected to a public resolver**, `1.1.1.1` by default:

```
iptables -t nat -I PREROUTING 1 -i br-lan -p udp --dport 53 -j DNAT --to-destination 1.1.1.1
```

That is a real trade and it is not subtle:

- Your clients no longer use the router's resolver, so **local hostname resolution stops working** while protected
- Any GL.iNet DNS features you rely on, **adblock, parental controls, custom overrides**, are bypassed
- Queries go to Cloudflare in plaintext rather than to whatever you had configured

Change it, or point it at a resolver you prefer:

```sh
uci set tailscale.settings.ks_dns_redirect='9.9.9.9'
uci set tailscale.settings.ks_dns_redirect6='2620:fe::fe'
uci commit tailscale
gl-ts-killswitch reconcile
```

### Why redirect rather than block

Redirecting turns client DNS into **ordinary forwarded traffic**, which the passive rule already governs, so DNS inherits exactly the same behaviour as everything else with no extra machinery:

```
tunnel up    ->  DNAT, routed via tailscaled's rule at 5270, resolved through the exit node
tunnel down  ->  DNAT, iif matches 5279, unreachable
```

The obvious alternative, rejecting client queries at `INPUT` while protected, was shipped briefly and is **wrong**. It is an active block, so it killed all client DNS the entire time the kill switch was armed, including while the tunnel was perfectly healthy. That was caught on hardware, not in review.

Blocking the resolver's *upstream* instead is also wrong, and worse: on OpenWrt `/etc/resolv.conf` points at `127.0.0.1`, so `tailscaled` resolves through dnsmasq too. Cutting that path leaves it unable to find its own control plane, so the tunnel can never re-establish and the block never lifts.

**IPv6 caveat.** The v6 redirect is attempted but NAT66 is not present on every build. If it fails you get a `WARNING` in the log, and on a LAN with IPv6 where the router advertises itself as a resolver, v6 queries can still leak. Check `logread -e gl-ts-killswitch` after arming.

## Install

From your workstation:

```sh
./deploy.sh myrouter            # any Host in ~/.ssh/config
./deploy.sh root@192.0.2.1      # or an address
```

Or copy the tree to the router and run `sh install.sh` there.

## Verifying it actually works

The only test that counts is killing the tunnel and confirming you get **nothing** rather than a fallback.

```sh
# 1. baseline, from a LAN client: note the exit node address
curl -s https://ifconfig.me

# 2. confirm it decided to protect
gl-ts-killswitch status          # desired: protect / rules live: yes

# 3. break the tunnel
/etc/init.d/tailscale stop

# 4. from a LAN client again
curl -s --max-time 10 https://ifconfig.me
#    PASS: times out
#    FAIL: returns your local WAN address  ->  you are leaking

# 5. restore
/etc/init.d/tailscale start
```

Step 4 is the point. Anything other than a failure there means this is not doing its job.

Then confirm the other direction, that it gets out of your way: clear the exit node in the GL.iNet UI, check `status` flips to `open`, and that LAN clients browse normally.

**Give yourself an escape before you start.** `gl-ts-killswitch override off` frees a blocked router, and it works because LAN-to-router traffic is never blocked. Better still, have the router restore itself on a timer rather than trusting your session to survive:

```sh
cat > /root/ks-retest.sh <<'EOF'
#!/bin/sh
sleep 5
/etc/init.d/tailscale stop
sleep 40
/etc/init.d/tailscale start
sleep 8
gl-ts-killswitch reconcile
EOF
chmod +x /root/ks-retest.sh
start-stop-daemon -S -b -x /root/ks-retest.sh
```

This is not hypothetical caution. Running the test without it stranded a real router, and rebooting only re-armed it.

### Verification record

v0.8.0, GL-A1300 (Slate Plus), firmware 4.5.22, OpenWrt 21.02, fw3, Tailscale 1.58.2, exit node on a separate GL router:

| Phase | Checked | Result |
|---|---|---|
| Armed, tunnel healthy | DNS resolution, fresh domain, HTTPS 200, egress via exit node, router SSH | pass |
| Tunnel killed | content blocked, DNS blocked, raw IP blocked, router still pingable, router SSH still working | **5 of 5** |
| Recovery | tunnel restored, exit node reattached, rules re-armed, connectivity returned | pass |

Earlier versions also confirmed: survives a firmware upgrade via `keep.d` (4.5.19 to 4.5.22), and disarms itself when Tailscale is switched off in the GL UI.

## Commands

You should not need these day to day.

```
gl-ts-killswitch status         what it wants, what is live, and why
gl-ts-killswitch reconcile      make reality match intent once
gl-ts-killswitch teardown       remove every rule, leaving your override alone
gl-ts-killswitch override on    force protection on regardless of Tailscale
gl-ts-killswitch override off   force it off
gl-ts-killswitch override auto  hand control back to the automation
```

`status` reports desired state and live rules **separately and per interface**. The failure worth watching for is `desired: protect` alongside `routing rules: INCOMPLETE`, which means you believe you are protected and are not.

## Limitations, honestly

- **The config trigger may not fire.** `procd_add_reload_trigger` responds to `reload_config` / ubus `config.change`, not to a bare `uci commit`. Whether GL's proprietary UI calls it after writing Tailscale settings is unverified. If it does not, intent changes wait for the next interface event instead of applying immediately.
- **An exit node set from the CLI does not reach uci.** `tailscale set --exit-node=...` bypasses the UI entirely. The daemon's prefs are read as the primary signal, but only when something prompts a reconcile. Run `gl-ts-killswitch reconcile` after setting one by hand.
- **`tailscale.settings.exit_node_ip` does not exist on every firmware.** Verified absent on a Slate Plus running 4.5.19. Where it is missing, intent comes from the daemon's prefs plus the on-disk cache, which is why that cache is not redundant: it is the only thing that can answer once the daemon is gone.
- **Router traffic is not blocked.** The rules match on ingress interface, and locally generated packets have no ingress interface, so traffic originating on the router itself still uses the WAN. That is deliberate: it is what keeps SSH alive so you can recover. Covering the router too is a larger change with real lockout risk.
- **IPv6 routing is covered, IPv6 DNS may not be.** The v6 block rule is installed unconditionally alongside the v4 one. The v6 DNS redirect needs NAT66, which not every build has; failure is logged as a `WARNING` rather than assumed away.
- **Does not compose with the GL.iNet VPN client.** WireGuard and OpenVPN on GL firmware use fwmark-based routing that claims traffic before Tailscale's exit node rules. Run one or the other, not both.
- **Beta target.** GL.iNet's Tailscale integration is labelled Beta and its behaviour changes between firmware versions. Re-run the verification above after any firmware update.
- **Not a DNS leak fix.** This stops traffic taking the wrong path. It does not audit what your resolver is doing.

## Persistence

| Event | Handled by |
|---|---|
| Reboot | init at START=99 |
| `/etc/init.d/network restart` | ifup hotplug hook |
| IPv6 prefix delegation or ISP renumber | same hook, which is why it also matches `ifupdate` |
| **Firewall reload** | **partially.** A reload triggered by a config *change* fires the trigger. A bare `/etc/init.d/firewall reload` with no config delta, which GL firmware issues on some events, does not: the DNAT rules are flushed and nothing restores them until the next interface event. Run `gl-ts-killswitch status` if you have been toggling things in the GL UI |
| Firmware sysupgrade | `/lib/upgrade/keep.d/`, including the `rc.d` symlink so the triggers stay registered |

## Prior art

[`gl-tailscale-fix`](https://github.com/RemoteToHome-io/gl-tailscale-fix) by RemoteToHome-io is a broader, more mature take on the same problem, and it independently arrived at the same core design: an `ip rule` at priority 5279 matching `iif br-lan` / `br-guest`. That convergence is the best validation this approach has.

**For most people it is the better choice.** It is actively maintained, tested across 14 models on both fw3 and fw4, installs and removes through `opkg`, integrates with the GL UI, and adds exit node advertisement, guest routing, Tailscale SSH and a subnet routing fix. It also ships space-optimised Tailscale binaries (~5.3MB against upstream's ~52MB), which matters because running `tailscale update` on a small-flash router can exhaust the overlay filesystem and brick it.

Three things differ here, and they are the only reasons to prefer this:

| | gl-tailscale-fix | this |
|---|---|---|
| Detection | watchdog polling every 5s | procd triggers, no background process |
| DNS | **none.** Verified across all 1,270 lines of `ts-fix-reapply`, `ts-fix-watchdog` and `rpc/ts-fix`: no `dport 53`, no dnsmasq, no redirect | DNAT, so DNS inherits the same passive block |
| Tunnel never comes up after boot | stays armed by design, "removing the exit node does not disarm it" | stays open, because blocking a tunnel you have never seen work is a trap rather than protection |

Implementation detail, for anyone comparing: they use `ip rule ... lookup 100` with an `unreachable default` in table 100; this uses `type unreachable` on the rule directly. Same effect, one fewer moving part here, more explicit there. Genuinely a wash.

**Do not run both.** They both claim priority 5279.

## Licence

MIT. See [LICENSE](LICENSE).
