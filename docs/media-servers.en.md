# Connect a media server

[Back to Seat](../README.en.md) · [Playback guide](playback.en.md) · [简体中文](media-servers.md)

On first launch, pick a server on the home screen. To add another, open the server menu in the sidebar, choose 添加服务器 and select the server type (服务器类型). Sign in, select one or more movie or TV libraries and click 添加媒体库. You can change your selection, sign in again or remove the connection under 管理服务器.

## Choose the right connection

| Server | What you need | Address and playback |
| --- | --- | --- |
| Emby | An account on the server | Usually HTTP port 8096 on a LAN. Direct Play or server transcoding. |
| Jellyfin | An account on the server | Usually HTTP port 8096 on a LAN. Direct Play or server transcoding. |
| Plex | A Plex account or server token | Sign in through your browser or enter the address manually, usually on port 32400. Direct Play only. |
| fnOS (飞牛私有云) | A 飞牛影视 account | Defaults to HTTP port 8005 and an empty path. Check the media service port, which may differ from the NAS admin port. Direct Play only. |
| ZSpace (极空间影视) | A media library account from 极影视 | Defaults to HTTP port 8021 and `/emby`. Check both on the device. Direct Play only. |
| UGREEN (绿联云) | Enable the media service and create a library account under 影视中心 → 设置 → 媒体服务器 | Defaults to HTTPS port 9443 and `/emby`. Plays the original file URL returned by the service. |
| KinoFlow | The full server URL, username and token from Settings | Paste the official HTTPS URL, usually ending in `/emby`. Direct Play requires a valid cloud drive authorization. |
| Emby-compatible (Emby 兼容) | A server with the compatibility API enabled and a library account | Enter the port and path. Seat uses a subset of the API to browse and play originals. |

Emby, Jellyfin and Plex each use their own APIs. The other connections use compatible interfaces. Features vary by firmware and server implementation. This menu does not accept SMB or WebDAV shares.

Paste the full address or enter host, port and path separately. Include any reverse proxy path. Use HTTP only on a trusted local network and HTTPS for remote access. Verify self-signed certificate fingerprints through a trusted channel. KinoFlow requires a system-trusted HTTPS certificate. Keep tokens, private URLs and signed media links out of public reports.

## Plex

1. Choose Plex 账号 → 登录 Plex and authorize Seat on the Plex website in your browser. Return to Seat.
2. Check the account, server and address before choosing 连接服务器. Seat prefers a direct HTTPS connection. Use only addresses you trust. Plex Relay is unsupported.
3. For manual setup, choose 手动输入令牌 and enter your server address without `/web` and a valid [X-Plex-Token](https://support.plex.tv/articles/204059436-finding-an-authentication-token-x-plex-token/). Keep the token out of the URL. Never enter a Plex password in that field.

Signing in again with the same account and server lets you change the address. Seat treats a new manual token as a separate connection to keep different viewers’ progress apart.

Seat reads movie and TV sections, lists seasons, episodes and versions, and reports progress on the Plex timeline. It remembers where you stopped during a rewatch. You can play single-file versions, select available text subtitles and mark a film or episode watched or unwatched. Multi-part files and Plex transcoding are unsupported. Plex ratings are separate from favorites.

## NAS and KinoFlow

- **fnOS and ZSpace** list titles by library. Continue Watching on the home screen uses the current library. The sidebar combines the selected libraries. If progress is available only for individual episodes, resume from the series page. Seat expands ZSpace collections when the server lists only collections.
- **UGREEN and Emby-compatible servers** supply the original playback URL. Favorites and watched status are available for movies and series with numeric IDs where the server supports them. Some servers change the reported duration after saving progress. When Seat can identify one version and its duration, it shows the remaining time. Otherwise, it shows elapsed time and estimates the progress bar from the catalog duration.
- **KinoFlow** sends sign-in credentials only to `kinoflow.cn` or its subdomains over standard HTTPS. Seat follows one 302 redirect to an allowed HTTPS host without forwarding the server token, cookies or authorization header. Allowed destinations are `*.115cdn.net`, `*.guangyacdn.com`, `vip.123pan.cn`, `download-cdn.123pan.cn` and `*.pd1.123pan.cn`. Seat rejects other domains, additional redirects and external playlists. If browsing works but playback fails, check the token and cloud drive authorization.
- **fnOS, ZSpace and KinoFlow** do not offer manual favorites or watched toggles in Seat. Progress sync depends on the server. If Seat cannot confirm a write, it keeps a local resume point for the next time you open the title.
