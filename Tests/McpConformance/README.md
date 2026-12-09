# MCP client conformance

Run the official MCP client scenarios against the Swift coding agent on macOS. Use macOS 15 or later, Swift 6.2 or later, Node with TypeScript type stripping, npm with `npx`, and a POSIX shell. The first run needs network access to fetch the Swift dependencies and `@modelcontextprotocol/conformance@0.2.0-alpha.11`. The runner disables npm install scripts. Node v22.23.1 runs the script directly.

From the PiSwift root, run these commands.

```sh
cd Tests/McpConformance
swift build -c debug
node run.ts
```

## What the suite measures

For each protocol mode, the runner lists the applicable scenarios. The suite starts a local HTTP server and a new Swift client for each scenario. The coding agent uses its normal HTTP connection for an `mcp.json` entry. The three 2025 modes leave the protocol field unset. The server and client negotiate a revision. For `2026-07-28`, the entry has an explicit protocol pin. The client starts with `server/discover`.

The client uses the same OAuth sign-in function that `/mcp` calls. A simulated browser reads the authorization response and delivers its redirect to the real macOS loopback listener. Each scenario gets an in-memory credential store and up to three sign-ins. The MCP request timeout is 20 seconds. The suite scenario timeout is 30 seconds.

The runner compares checks with `baseline.json`. It ignores `INFO` and `SKIPPED`. A repeated check ID passes only if every reported instance passes. The extra `pi-client` check records whether the driver completed the scenario. An expected refusal can cause `pi-client` to fail even when the suite confirms correct behavior.

A missing scenario, a missing previously passing check, or a failure outside the expected failures makes the runner exit with an error. It also reports checks that now pass.

## Options

```sh
node run.ts --mode 2025-11-25 --scenario auth/scope-step-up --verbose
node run.ts --mode 2026-07-28 --scenario http-standard-headers --keep-results
node run.ts --update-baseline
```

Repeat `--mode` or `--scenario` to select a subset. Use `--verbose` to see the suite output and the client log. Use `--keep-results` to retain the raw checks and client reports in the printed temporary directory. Use `--update-baseline` only for a full run. Review all changes against the previous Swift results and the TypeScript baseline at pi-mono tag `v1.8.0`.

## Known failures

| Scenario and mode | What happened |
| --- | --- |
| `auth/authorization-server-migration`, July 2026 | **Open defect shared with the tag.** The protected resource changes its authorization server. The client uses cached discovery data and never registers at the new server. |
| `request-metadata`, July 2026 | The pin makes the protocol header, request metadata, and client identity checks pass. The fixture rejects the first POST and offers the revision the client already sent. Pinned discovery reports the rejection. The retry and `pi-client` checks fail. The tagged TypeScript client also sends discovery once in pinned mode (`packages/mcp/src/client.ts:421–428`). It would fail the same retry check. Its auto mode can follow a rejected `initialize` with discovery. |
| `auth/basic-cimd`, November 2025 and July 2026 | The default Swift coding agent uses dynamic client registration (DCR). The fixture expects a specific Client ID Metadata Document URL. The tagged client uses a pi.dev URL. Both fail the document identity check. DCR gives Swift additional passing registration checks here and in July's `auth/offline-access-scope`. |
| `elicitation-sep1034-client-defaults`, November 2025 | The coding agent has no elicitation handler. The general check and all five default-value checks fail. |
| `sep-2322-client-request-state`, July 2026 | Two tools ask for elicitation. The client reports the unsupported input. The suite cannot observe the retried request ID, omitted state, or echoed state. |
| `auth/scope-retry-limit`, November 2025 and July 2026 | The server keeps rejecting the scope. The driver stops after three sign-ins. The suite checks pass and `pi-client` records the refusal. |
| `auth/resource-mismatch`, `auth/iss-supported-missing`, `auth/iss-wrong-issuer`, `auth/iss-unexpected`, `auth/iss-normalized`, `auth/metadata-issuer-mismatch`, July 2026 | The client rejects a mismatched resource or an invalid issuer response. Each suite check passes. Only `pi-client` fails. |

In July 2026 mode, the pin also makes `sep-2243-client-includes-standard-headers` pass in `http-standard-headers`. The driver calls the listed tools and reads the first listed resource.

After a tool returns HTTP 403 with an insufficient-scope challenge, the next sign-in requests both the granted scope and the new scope. All 13 November and 15 July `auth/scope-step-up` checks pass. A full comparison matched the updated Swift baseline across all 59 mode/scenario pairs, with 587 passes and 24 failures.
