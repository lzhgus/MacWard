# Security policy

## Supported versions

Before the first stable release, the current release candidate is supported. Once a stable release is available, security fixes target the latest stable release. Older builds and forks are outside this policy.

## Report a vulnerability privately

Open this repository’s **Security** tab, choose **Advisories** and select **Report a vulnerability**. Use [GitHub’s private reporting form](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/report-privately). Please keep the details out of public issues, pull requests and discussions.

Please include the MacWard build, macOS version, relevant tool versions, what you expected, what happened and the smallest steps that reproduce it. Use a temporary folder and invented settings. Replace real paths, project names, account names, keys and tokens with placeholders. Don’t attach original configuration files, private keys or full command lines.

## What to report

- A supported check shows **Normal** even though the conditions for a risk are present.
- A scan reads outside its intended scope, exposes secrets or executes instructions from a project.
- A change or undo edits the wrong file, changes another setting, bypasses confirmation, overwrites a later edit or weakens file permissions.
- A build or update to the source introduces a way to tamper with the app or its results.

For ordinary bugs and feature requests, use a public issue with sensitive details removed. If you’re unsure whether something affects security, use the private form.
