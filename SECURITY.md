# Security policy

## Reporting a vulnerability

Please report security issues in this plugin, or in the Graspium API it talks to, privately:

- E-mail: felix@graspium.com
- Or GitHub's private vulnerability reporting on this repository (Security > Report a
  vulnerability), when it is enabled.

Please do not open a public issue for a vulnerability. Include the plugin version (shown in
KOReader's *Plugin management*), the KOReader version and device, and steps to reproduce. Do not include your device token or any
other secret: a token can be revoked in Graspium > Settings > KOReader at any time.

We aim to confirm a report within a few working days and will tell you what we do about it.

## Scope

In scope: the code in this repository, and how it handles what the server sends (file names,
sizes, highlights, positions, answers), the device token and the network connection.

The Graspium service itself is not open source. Reports about the API the plugin uses are welcome
at the same address; please test only against your own account, do not access other users' data,
and do not run load or brute-force tests against graspium.com.

## Supported versions

Only the latest release gets fixes.
