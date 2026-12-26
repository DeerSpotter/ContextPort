# ContextPort device helper

Install the matching bundled DEB and jailbreak Python 3. The IPA alone cannot install a system service. This independent helper combines file access and WebDAV on loopback port 8092. The embedded sample stays on 8091.

In a root terminal set P=/var/jb for rootless or P= for rootful. Run the following only if you want the paired device browser to read the filesystem from /. Keep the displayed key private. To narrow access edit private/grants.json before loading. The same key authorizes local MCP reads. No writes are granted by default.

```sh
cd "$P/usr/share/contextport-ios-mcp" || exit 1
"$P/usr/bin/python3" -I ContextPortHelper pair
install -m 644 com.contextport.ios-mcp.plist "$P/Library/LaunchDaemons/"
launchctl load "$P/Library/LaunchDaemons/com.contextport.ios-mcp.plist"
```

Enter the key in Device MCP → Independent device helper. Verify the displayed effective UID and open a known directory. UID 0 does not guarantee access to protected data. Links and special files are excluded. Chat folder permissions remain separate. Use the canonical /private/var path.

Before uninstalling, unload the same plist with launchctl unload and remove its installed copy. To revoke a key, stop the service, remove private/pairing, run pair again and reload. Forgetting a key in the app only removes its local copy. Check /var/log/contextport-helper.log for startup errors.
