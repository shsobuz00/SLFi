# Security review: Arc Universal CCTP Bridge & Vault

Date: 14 Nov 2026. Network: Arc Testnet. Scope: six deployed contracts and the frontend.

This is a best-effort review using automated analysis, a functional review and unit tests. It is not a substitute for a paid third-party audit before any mainnet use.

## Contracts in scope

| Contract | Address | Result |
|---|---|---|
| ArcVault (staking vault) | 0x8bdb27...98ad2b | 1 Medium, 1 Medium (mitigated), 1 Low |
| InheritanceFactory and InheritanceWallet (nominee, 60-day sweep) | 0x6769...1ba7 | No findings |
| MilestoneEscrow | 0x2f70...6403 | 1 Low (reviewer rated Critical, see below) |
| TreasuryMultisig and TreasuryFactory | factory 0xe812...6420 | No findings |
| BatchPayment (batch and payroll payments) | 0x7ccc...a3bb | 1 Low (error detail) |

## Findings

### Medium: vault bridge-deposit route does not verify that a message is a USDC burn
- Where: `ArcVault.claimAndDeposit` / `_parseClaim`.
- Issue: the vault checks the mint recipient and net amount in the message body, but not that the message came from the genuine token messenger. A crafted attested message could earn the +1% bridge bonus on a deposit the caller funds themselves.
- Impact: bounded. It cannot create unbacked principal (the vault credits the USDC it actually receives) and cannot take anyone's principal. It can drain the voluntary reward pool slowly through the extra bonus.
- Status: open. The vault is immutable, so a fix needs a new vault and a migration. Not done: it needs your decision because positions would move.
- Recommended fix in a new version: bind accepted messages to the canonical local token messenger and its remote peer, and verify the burn token maps to the configured USDC.

### Medium: anyone can submit a bridge message first (front-running the vault bonus)
- Where: `claimAndDeposit` / `claimToWallet` with an unrestricted destination caller.
- Impact: a third party can consume the message, so the recipient still gets the USDC in their wallet but loses the bridge bonus. No loss of principal.
- Status: mitigated in the app. Every burn from this app names the vault as the only allowed relayer. A message created elsewhere with an open destination caller is still exposed.

### Low: escrow refund to a blocklisted payer (reviewer rated Critical; rated Low here)
- Where: `MilestoneEscrow._refund`.
- Issue: if the payer is blocklisted by the token issuer after funding, refunds to that payer revert and stay in the escrow.
- Why Low: only that payer's own refunds are affected, and those funds are frozen by the issuer for any transfer anyway. A contributor's earned payment uses a separate path and is not blocked by the payer's status. The reviewer's higher rating was not independently confirmed; this is my triage.
- Status: accepted. A future version could let a blocklisted payer name a different refund address.

### Low: custom errors lack context values
- Where: `ArcVault.AmountTooLarge`, `MilestoneEscrow.InvalidMilestone`, `BatchPayment.LengthMismatch`.
- Status: not changed. Informational only.

## Checks requested

1. Reentrancy and access control: every state-changing function that moves funds is guarded against reentrancy or follows checks-effects-interactions. Release, sweep and execute functions are restricted to the right role (payer, contributor, arbiter, nominee, treasury owner). Unit tests attempted reentrancy through malicious tokens and transmitters; each attempt was blocked.
2. Arithmetic and precision: no overflow found. Reward and penalty math rounds down, never above the stated rate, and fuzz tests over 6-decimal amounts held. Principal is never used to pay rewards.
3. External calls, front-running, grace period: external call results are checked. The nominee sweep opens exactly at lock end plus 60 days (one second earlier reverts, the exact second succeeds), only the nominee can sweep, the owner can always withdraw first, and a position cannot be swept twice.
4. Secrets in the frontend: none found in `src` or the built output sources. Only public values use the `NEXT_PUBLIC_` prefix (addresses, deployment blocks, chain data). The private RPC proxy token is not read by the app.

## Frontend fixes made

- Added a `.gitignore`. The project had none, so `.env`, `.circle/` and the trace and console logs could have been pushed to GitHub.
- Vault claim hardening: the app no longer trusts the relayer address inside an attestation response. It only accepts the configured vault, and refuses an attestation reporting more than you burned. A tampered response can no longer redirect a call or inflate an approval.
- Saved browser data (bridge history, payrolls) is now shape-checked on load, so a corrupted or tampered entry is dropped instead of reaching a contract call.
- Report and paystub windows are opened without a link back to the app.

Already in place: generated HTML is escaped, CSV exports guard against formula injection, proof links open only for http and https, approvals are exact amounts (never unlimited), and money math uses exact integers (floating point is only used for chart display).

## Test and analysis coverage

- Unit tests: 405 passing across the vault, inheritance, escrow, multi-sig, factory and batch contracts (fuzz and invariant tests included). The multi-sig invariant file passed at full size earlier but takes about 8 minutes, so the final full run used a shorter setting for it.
- Slither on all six contracts: no actionable results (informational items only).

## Not covered

- Behaviour against the real Arc USDC and EURC contracts (blocklist or pause reverts) was not exercised on a fork.
- Real CCTP attestation validation, which the tests replace with a mock transmitter.
- Third-party services the app calls (Circle's attestation API, the Arc explorer API, public RPCs) are trusted for availability only; contracts re-verify what matters.
- No mainnet review. Do not use these contracts with real funds without an independent audit.

## Audit Provenance

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 7 | cctp-messaging-layer-recipient-not-validated, custom-error-context-parameters |
| functional-auditor | yes | 10 | — |
