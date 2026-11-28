# Security

Report a vulnerability privately through this repository's **Security** tab: choose **Report a vulnerability**. Please do not open a public issue for it.

Say what an attacker can do, on which version (`pool --version`), and how to reproduce it. We will tell you when a fix ships.

`pool` runs with your Photos access, and with Full Disk Access when you give it, so reports about these are the most useful:

- a file, photo caption, album title or other library text that makes `pool` or an agent using it run something
- a way to upload a photo without `--accept-upload`
- a provider key leaving its file, or reaching a host other than the one it was stored for
- `pool uninstall` removing something `pool` did not write
