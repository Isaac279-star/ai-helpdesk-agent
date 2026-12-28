# AI Help Desk Agent

**AI ticket triage + human-approved Active Directory account unlocks, built in a home lab.**

A local AI model reads new help desk tickets in GLPI, sorts them by category and priority, and suggests troubleshooting steps for the technician. For account lockouts, a technician approves the fix with one command, and a PowerShell agent on the domain controller safely unlocks the account and writes an audit note back to the ticket.

![Architecture](docs/architecture.svg)

---

## What it does

| Step | Who | What happens |
|---|---|---|
| 1 | End user | Submits a ticket in GLPI ("I'm locked out") |
| 2 | Triage bot | Picks up the new ticket through the GLPI REST API |
| 3 | Local AI (Ollama) | Classifies it: category, priority 1-5, summary, suggested fix, security flag |
| 2 | Triage bot | Posts a **private** AI note for the technician and sets the priority |
| 4 | Technician | Reviews it and replies with a private follow-up: `/approve-unlock` |
| 5 | AD agent | Sees the approval, runs its safety checks |
| 6 | AD agent | Unlocks the account in Active Directory and posts the result to the ticket |

The AI only **suggests**. Nothing changes in Active Directory until a technician approves it.

## Tech stack

| Area | Tools |
|---|---|
| Ticketing | GLPI 11 (Docker + MySQL), GLPI legacy REST API |
| AI | Ollama, `llama3.2:3b` running locally on CPU (no cloud, no data leaves the lab) |
| Automation | Python 3 (`requests`), PowerShell 5.1, Bash |
| Identity | Windows Server 2019, Active Directory Domain Services (`isarpong.lab`) |
| Infrastructure | VMware Workstation Pro 17, Ubuntu 24.04, NAT lab network |

## Security design

- **Least privilege:** the AD agent uses `svc-adagent`, a service account delegated with `dsacls` to read/write **only** the `lockoutTime` attribute on users in the `Lab Users` OU. It cannot reset passwords or change anything else.
- **Separation of duties:** only listed technicians can approve, and a requester can never approve their own unlock.
- **Admin accounts protected:** the agent refuses any account in Domain Admins, Administrators or other privileged groups, including **nested** membership. AdminSDHolder adds a second layer by stripping inherited permissions from admin accounts.
- **Full audit trail:** every decision (success or refusal) is posted as a private note on the ticket and written to `agent.log`.
- **Separate API access per component:** the triage bot and AD agent each have their own GLPI user and API client. The AD agent's API client only accepts connections from the domain controller's IP.
- **No secrets in code:** tokens live in `tokens.txt` files outside the repo (see `.gitignore`); the service account password is stored with Windows DPAPI (`Export-Clixml`) and can only be decrypted by the account that saved it.

## Results

### AI triage: v1 vs v2

v2 added clearer instructions with examples, a lower temperature, and keyword safety rules (outage and phishing) applied after the AI.

| Ticket | v1 result | v2 result |
|---|---|---|
| Locked out | Password/Account, priority 3 | Password/Account, priority 3 |
| Strange email (phishing) | Email, priority 2 | **Security, priority 4** + security flag |
| No internet on 3rd floor | Network, priority 2 | **Network, priority 5** |

### AD agent security tests

| Test | Approver | Account | Result |
|---|---|---|---|
| Normal unlock | tech | jdoe | SUCCESS: unlocked |
| Repeat run on a handled ticket | - | jdoe | Skipped, no duplicate action |
| Self-approval | jdoe | jdoe | REFUSED: not an authorized approver |
| Admin account | tech | itadmin | REFUSED: protected account (Administrators, Domain Admins) |
| Full end-to-end, no manual steps | tech | jdoe | SUCCESS: bot note, approval, unlock, audit note |

## Repository layout

```
ai-helpdesk-agent/
├── README.md
├── docs/
│   ├── architecture.svg
│   └── architecture.png
├── ubuntu/                   # runs on the Ubuntu VM
│   ├── triage_bot.py         # AI triage bot
│   ├── run.sh                # loads tokens, starts the bot
│   ├── start-glpi.sh         # starts GLPI + checks Ollama
│   └── tokens.example.txt
└── windows/                  # runs on the domain controller
    ├── ADAgent.ps1           # approval-based AD unlock agent
    └── tokens.example.txt
```

## Setup (summary)

### Ubuntu VM (GLPI + triage bot)
1. Install Docker and run GLPI with the official compose files from [glpi-project/docker-images](https://github.com/glpi-project/docker-images).
2. In GLPI: enable the legacy REST API and login with external token, create an API client and a `triagebot` user (Technician profile), and generate tokens.
3. Install [Ollama](https://ollama.com) and run `ollama pull llama3.2:3b`.
4. Copy `ubuntu/` to `~/triage-bot/`, put your tokens in `~/tokens.txt` (format in `tokens.example.txt`, then `chmod 600`), and run `~/triage-bot/run.sh`.

### Windows Server (AD agent)
1. Promote the server to a domain controller and create an OU for normal users.
2. Create the service account and give it unlock-only rights:
   ```powershell
   dsacls "OU=Lab Users,DC=isarpong,DC=lab" /I:S /G "ISARPONG\svc-adagent:RPWP;lockoutTime;user"
   ```
3. In GLPI: create an `ad-agent` API client restricted to the DC's IP and an `adagent` user (Technician profile).
4. Copy `windows/ADAgent.ps1` to `C:\ADAgent\`, add `tokens.txt`, save the service account credential with `Export-Clixml`, and lock the folder to Administrators and SYSTEM.
5. Register it as a scheduled task that runs at startup.

## Lessons learned

- **PowerShell 5.1 returns JSON lists as a single object.** The agent failed with `Cannot convert System.Object[] to System.Int32` once a ticket had more than one follow-up. Fixed by unrolling the API response.
- **Lockout policy applies to service accounts too.** Repeated failed credential tests locked `svc-adagent`, a real-world cause of "the automation stopped working" tickets.
- **Docker changes the source IP.** The bot reaches GLPI through Docker's network, so the API client had to allow the Docker range instead of `127.0.0.1`.
- **Small local models need guardrails.** A 3B model under-rated outages and missed phishing until the prompt had examples and keyword rules backed it up. On CPU, JSON mode needed an output cap (`num_predict`) to prevent timeouts.

## Future improvements

- Set the ticket to Solved automatically after a successful unlock
- Use GLPI's built-in Approvals instead of a follow-up command
- Fill GLPI's Category field from the AI's category
- Add password reset with a one-time password sent to the user's manager

## Author

**Isaac Sarpong** - IT Administration & Security student, Seneca Polytechnic

Built as a holiday home-lab project, December 2026.
