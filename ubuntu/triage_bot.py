"""
AI Ticket Triage Bot - v2
Author: Isaac Sarpong

What it does:
  1. Logs in to GLPI through its REST API (as the "triagebot" technician user)
  2. Pulls tickets with status "New" that don't already have an AI note
  3. Asks a local LLM (Ollama) to sort each one: category, priority, suggested fix
  4. Applies simple safety rules on top of the AI (outages, phishing)
  5. Posts the result as a PRIVATE note on the ticket and updates its priority

The bot only suggests. A human tech reads the note and decides what to do.

v2 changes:
  - Clearer instructions + examples for the AI (better priorities)
  - Rule-based safety net: outages and phishing always get high priority
  - Security-flagged tickets are always categorized as Security
  - Suggested fix is always shown as clean numbered steps
  - Skips tickets that already have an AI note (safe to restart)
  - Longer timeout + keeps the model loaded in RAM (no first-ticket timeout)

Setup:
  sudo apt install -y python3-requests
  Environment variables (never hard-code tokens):
    GLPI_URL        e.g. http://localhost/apirest.php
    GLPI_APP_TOKEN  from Setup > General > API > API client
    GLPI_USER_TOKEN from the triagebot user's "API token"
    OLLAMA_MODEL    optional, default llama3.2:3b
"""

import json
import os
import time

import requests

GLPI_URL = os.environ["GLPI_URL"].rstrip("/")
APP_TOKEN = os.environ["GLPI_APP_TOKEN"]
USER_TOKEN = os.environ["GLPI_USER_TOKEN"]
OLLAMA_URL = os.environ.get("OLLAMA_URL", "http://localhost:11434/api/chat")
MODEL = os.environ.get("OLLAMA_MODEL", "llama3.2:3b")
CHECK_EVERY = 60      # seconds between checks
AI_TIMEOUT = 300      # seconds to wait for the AI (CPU-only VMs are slow)
NOTE_MARKER = "[AI TRIAGE"

CATEGORIES = ["Password/Account", "Network", "Printer", "Hardware",
              "Software", "Email", "Security", "Other"]

# GLPI priorities: 1=Very low, 2=Low, 3=Medium, 4=High, 5=Very high
SYSTEM_PROMPT = f"""You are a Tier 1 IT help desk triage assistant.
Read the ticket and reply ONLY with JSON in this exact shape:
{{
  "category": one of {CATEGORIES},
  "priority": a whole number 1-5,
  "summary": "one sentence describing the problem",
  "suggested_fix": "numbered troubleshooting steps for the technician, as ONE string, one step per line",
  "auto_fixable": true or false,
  "security_flag": true or false
}}

How to choose priority (judge IMPACT: how many people, and how urgent):
  5 = Very high: outage for many users, a whole floor/site/department down, or an active security incident
  4 = High: possible phishing/malware/breach, or one user completely unable to work
  3 = Medium: one user blocked but has a workaround, or a locked account
  2 = Low: minor issue, one user, work can continue
  1 = Very low: question or cosmetic issue

Rules:
- If the ticket could be phishing, malware, a scam or a breach: category "Security", security_flag true, priority at least 4.
- auto_fixable is true ONLY for account unlocks or password resets.
- Never invent facts that are not in the ticket.

Examples:
Ticket: "My account is locked after too many password attempts."
-> {{"category": "Password/Account", "priority": 3, "auto_fixable": true, "security_flag": false, ...}}
Ticket: "Nobody in accounting can reach the internet."
-> {{"category": "Network", "priority": 5, "auto_fixable": false, "security_flag": false, ...}}
Ticket: "I got an email asking me to confirm my password at a link."
-> {{"category": "Security", "priority": 4, "auto_fixable": false, "security_flag": true, ...}}"""

# ---------- Safety-net rules (applied AFTER the AI) ----------
OUTAGE_WORDS = ["nobody", "no one", "everyone", "all users", "whole", "entire",
                "outage", "multiple users", "several users", "the whole team"]
SECURITY_WORDS = ["phishing", "malware", "virus", "ransomware", "hacked",
                  "breach", "suspicious", "scam"]
EMAIL_LURE_WORDS = ["link", "log in", "login", "password", "verify",
                    "attachment", "gift card", "payment"]


def apply_rules(text, result):
    """Simple keyword rules that override the AI when it under-reacts."""
    text = text.lower()
    reasons = []

    is_security = any(w in text for w in SECURITY_WORDS) or (
        "email" in text and any(w in text for w in EMAIL_LURE_WORDS))
    if is_security or result.get("security_flag"):
        if result["category"] != "Security" or result["priority"] < 4:
            reasons.append("possible phishing/security issue -> Security, priority >= 4")
        result["security_flag"] = True
        result["category"] = "Security"
        result["priority"] = max(result["priority"], 4)

    if any(w in text for w in OUTAGE_WORDS) and result["priority"] < 4:
        reasons.append("multiple users affected -> priority >= 4")
        result["priority"] = 4

    result["rule_overrides"] = reasons
    return result


processed = set()  # ticket IDs handled while this script is running


# ---------- GLPI ----------
def glpi_login():
    r = requests.get(f"{GLPI_URL}/initSession", headers={
        "App-Token": APP_TOKEN,
        "Authorization": f"user_token {USER_TOKEN}",
    }, timeout=15)
    r.raise_for_status()
    return r.json()["session_token"]


def glpi_headers(session):
    return {"App-Token": APP_TOKEN, "Session-Token": session,
            "Content-Type": "application/json"}


def get_new_tickets(session):
    r = requests.get(f"{GLPI_URL}/Ticket", headers=glpi_headers(session),
                     params={"range": "0-50"}, timeout=15)
    if r.status_code not in (200, 206):
        r.raise_for_status()
    return [t for t in r.json() if t.get("status") == 1]  # 1 = New


def already_triaged(session, ticket_id):
    """True if the ticket already has an AI note (so restarts don't repeat work)."""
    r = requests.get(f"{GLPI_URL}/Ticket/{ticket_id}/ITILFollowup",
                     headers=glpi_headers(session), timeout=15)
    if r.status_code not in (200, 206):
        return False
    return any(NOTE_MARKER in str(f.get("content", "")) for f in r.json())


def add_private_note(session, ticket_id, text):
    requests.post(f"{GLPI_URL}/ITILFollowup", headers=glpi_headers(session), json={
        "input": {"itemtype": "Ticket", "items_id": ticket_id,
                  "content": text, "is_private": 1}
    }, timeout=15).raise_for_status()


def set_priority(session, ticket_id, priority):
    requests.put(f"{GLPI_URL}/Ticket/{ticket_id}", headers=glpi_headers(session), json={
        "input": {"priority": priority}
    }, timeout=15).raise_for_status()


# ---------- AI ----------
def clean_steps(fix):
    """Turn whatever the model returned into clean numbered lines."""
    if isinstance(fix, list):
        steps = [str(s).strip() for s in fix
                 if str(s).strip() and not str(s).strip().replace(".", "").isdigit()]
        return "\n".join(f"{i}. {s}" for i, s in enumerate(steps, 1))
    return str(fix or "").strip()


def triage(title, body):
    r = requests.post(OLLAMA_URL, json={
        "model": MODEL,
        "stream": False,
        "format": "json",
        "keep_alive": "30m",  # keep the model in RAM between tickets
        "options": {"temperature": 0.2, "num_predict": 400},  # consistent + capped length
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"Title: {title}\n\nDescription: {body}"},
        ],
    }, timeout=AI_TIMEOUT)
    r.raise_for_status()
    result = json.loads(r.json()["message"]["content"])

    # Never trust AI output blindly: check every field
    if result.get("category") not in CATEGORIES:
        result["category"] = "Other"
    try:
        result["priority"] = min(5, max(1, int(result.get("priority", 3))))
    except (TypeError, ValueError):
        result["priority"] = 3
    result["suggested_fix"] = clean_steps(result.get("suggested_fix"))
    result["security_flag"] = bool(result.get("security_flag"))
    result["auto_fixable"] = bool(result.get("auto_fixable"))

    return apply_rules(f"{title} {body}", result)


PRIORITY_NAMES = {1: "Very low", 2: "Low", 3: "Medium", 4: "High", 5: "Very high"}


def format_note(r):
    lines = ["[AI TRIAGE - suggestion only, verify before acting]"]
    if r.get("security_flag"):
        lines.append("!!! SECURITY FLAG: possible phishing/malware - escalate to security !!!")
    lines += [
        f"Category: {r['category']}",
        f"Priority set to: {r['priority']} ({PRIORITY_NAMES[r['priority']]})",
        f"Summary: {r.get('summary', '')}",
        "",
        "Suggested fix:",
        r.get("suggested_fix", ""),
    ]
    if r.get("rule_overrides"):
        lines.append("\nSafety rules applied: " + "; ".join(r["rule_overrides"]))
    if r.get("auto_fixable"):
        lines.append("\nAUTO-FIX AVAILABLE: to unlock this account, a technician replies with a private follow-up: /approve-unlock (the AD agent checks the approver and refuses admin accounts)")
    return "\n".join(lines)


# ---------- Main loop ----------
def main():
    session = glpi_login()
    print(f"Logged in to GLPI. Using model {MODEL}. Checking every {CHECK_EVERY}s...")
    while True:
        try:
            for t in get_new_tickets(session):
                tid = t["id"]
                if tid in processed:
                    continue
                if already_triaged(session, tid):
                    processed.add(tid)
                    continue
                print(f"Triaging ticket #{tid}: {t['name']}")
                result = triage(t["name"], t.get("content", ""))
                add_private_note(session, tid, format_note(result))
                set_priority(session, tid, result["priority"])
                processed.add(tid)
                extra = " [rules applied]" if result["rule_overrides"] else ""
                print(f"  -> {result['category']}, priority {result['priority']}{extra}")
        except requests.HTTPError as e:
            if e.response is not None and e.response.status_code == 401:
                session = glpi_login()  # session expired, log in again
            else:
                print("HTTP error:", e)
        except Exception as e:
            print("Error:", e)
        time.sleep(CHECK_EVERY)


if __name__ == "__main__":
    main()
