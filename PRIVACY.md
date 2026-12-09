# Privacy Policy — nns-app Web Client

**Last updated: December 9, 2026**

## Overview

nns-app Web Client is a free, open-source browser extension developed as part of the GPL-licensed nns-app project. It allows users to route browser traffic through their selected nns-app HTTPS gateway.

Source code: https://github.com/Maximly/nns-app

## Data handled by the extension

The extension processes information explicitly provided by the user when importing an `.nnsweb` connection profile, including:

- Gateway hostname or IP address and port.
- Gateway and client identifiers.
- Authentication username and token.
- Connection configuration and certificate information.
- Selected profile and connection state.

This information is stored locally in the user's Chrome profile using Chrome's extension storage API.

## Data usage and sharing

User data is used exclusively to configure, authenticate and manage connections to user-selected nns-app gateways.

The extension does not include analytics, advertising, behavioral tracking or developer-operated telemetry.

The extension does not independently collect browsing history or inspect website content.

When connected, Chrome routes applicable browser traffic through the selected gateway. The gateway receives authentication information and network traffic as necessary to provide its proxy functionality.

Gateway operators may have their own logging, security and data retention practices. Users should connect only to gateways they trust.

The project does not sell user data or use it for advertising, profiling, creditworthiness assessment or lending purposes.

## Data storage and security

Connection profiles and authentication tokens are stored locally. The current extension does not provide separate application-level encryption for stored tokens.

Connections to the configured gateway use HTTPS.

## Data retention and deletion

Imported profiles remain stored until the user removes them or uninstalls the extension.

Chrome may separately retain proxy authentication credentials according to its own browser settings.

## Browser permissions

The extension uses the following permissions:

- **proxy:** Configures browser traffic routing through the selected gateway.
- **privacy:** Configures WebRTC IP handling to reduce the risk of proxy bypass.
- **storage:** Stores connection profiles and extension settings locally.
- **alarms:** Schedules periodic connectivity verification and automatic recovery.
- **webRequest / webRequestAuthProvider:** Answers proxy authentication challenges automatically with the credentials of the user-selected gateway, so no login dialog appears and no IP-based session authorization is used. The handler answers only challenges from the configured nns-app gateway (verified host, port and effective proxy configuration); website authentication challenges and other proxies are never touched. No browsing activity is read, recorded, or analyzed.
- **Host access (HTTP/HTTPS):** Required so the extension can observe proxy authentication challenges for requests routed through the user-selected gateway. Credentials are supplied exclusively to the configured gateway's proxy endpoint and are never sent to destination websites.

The extension does not use the `webRequest` APIs to monitor, record, or analyze browsing activity or website content.

## Chrome Web Store Limited Use compliance

The use of information received from Google APIs will adhere to the Chrome Web Store User Data Policy, including the Limited Use requirements.

## Changes to this policy

Updates to this privacy policy will be published in the public nns-app source repository.

## Contact

Privacy-related questions may be submitted through the project's GitHub issue tracker:

https://github.com/Maximly/nns-app/issues

Do not include passwords, authentication tokens or other confidential information in public issues.