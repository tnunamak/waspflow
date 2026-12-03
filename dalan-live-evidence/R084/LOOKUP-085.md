# Work ID lookup after the 0.8.5 cutover

The service started at 15:47:53 UTC from the installed 0.8.5 package (release commit 0e96dea2337896c07a9569ee9928bb6eb1fe6466). After cutover, `dalan get <id> --json` reported `status: finished` and the same request ID for each work ID from D1.

- Dot: `acp-59c58864a777619423041619`
- Muse: `acp-a8f131043848da8f54e11e5f`

The two work IDs were issued by the previous facade version. This is a read on the deployed 0.8.5 bridge and establishes that both retained handles resolve after upgrade.
