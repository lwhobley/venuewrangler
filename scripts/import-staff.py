#!/usr/bin/env python3
"""Send Venue Wrangler invitations from a BrightHR Employee Contacts export.

Install openpyxl, then set SUPABASE_URL and SUPABASE_ANON_KEY to the project's
public configuration. Supply a signed-in manager's access token at the hidden
prompt or through SUPABASE_ACCESS_TOKEN. Inviting someone as a venue manager
requires an organization owner or admin and any MFA configured for that operation.

    python scripts/import-staff.py staff.xlsx --org-id <uuid> --venue-id <uuid> --dry-run
    python scripts/import-staff.py staff.xlsx --org-id <uuid> --venue-id <uuid>

The normal invitation endpoint enforces venue permissions and sends email.
Recipients must authenticate with their confirmed email and accept before
receiving membership. The endpoint limits invitations per manager per day.
After a partial run, use --resume-from with the prior CSV report to retry the
remaining rows without resending successful invitations.
"""

from __future__ import annotations

import argparse
import csv
import getpass
import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

VENUE_ROLES = {"staff", "supervisor", "venue_manager"}
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", re.I)
EMAIL_RE = re.compile(r"^[^\s@]+@[^\s@]+\.[^\s@]+$")


def read_rows(path: str) -> list[dict]:
    import openpyxl

    wb = openpyxl.load_workbook(path, read_only=True, data_only=True)
    try:
        if not wb.worksheets:
            sys.exit("The workbook has no worksheets.")
        ws = wb.worksheets[0]
        rows = list(ws.iter_rows(values_only=True))
    finally:
        wb.close()
    if not rows:
        sys.exit("The workbook has no employee rows or headers.")
    header = [str(h or "").strip() for h in (rows[0] or ())]
    try:
        name_i = header.index("Name")
        email_i = header.index("Email (account)")
    except ValueError:
        sys.exit(f"Expected 'Name' and 'Email (account)' columns, found: {header}")
    title_i = header.index("Job title") if "Job title" in header else None

    def cell(row, idx: int | None) -> str:
        if idx is None or row is None:
            return ""
        try:
            if idx >= len(row):
                return ""
            return str(row[idx] or "").strip()
        except TypeError:
            return ""

    out = []
    for r in rows[1:]:
        if r is None:
            continue
        email = cell(r, email_i).lower()
        if not email:
            continue
        out.append(
            {
                "name": cell(r, name_i),
                "email": email,
                "title": cell(r, title_i),
            }
        )
    return out


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Api:
    def __init__(self, url: str, key: str, access_token: str):
        self.url = url.rstrip("/")
        self.key = key
        self.access_token = access_token
        self.opener = urllib.request.build_opener(NoRedirect())

    def call(self, method: str, path: str, body=None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.url + path, data=data, method=method)
        req.add_header("apikey", self.key)
        req.add_header("Authorization", f"Bearer {self.access_token}")
        req.add_header("Content-Type", "application/json")
        try:
            with self.opener.open(req, timeout=30) as resp:
                raw = resp.read()
                return resp.status, (json.loads(raw) if raw else None)
        except urllib.error.HTTPError as e:
            try:
                return e.code, json.loads(e.read())
            except ValueError:
                return e.code, None
        except (OSError, ValueError):
            return 0, {"error": "no_valid_response"}

    def venue_org(self, venue_id: str) -> str | None:
        q = urllib.parse.urlencode({"id": f"eq.{venue_id}", "select": "organization_id"})
        status, body = self.call("GET", f"/rest/v1/venues?{q}")
        if status != 200:
            sys.exit(f"Could not verify the venue ({status}). Check your project and manager session.")
        return body[0]["organization_id"] if body else None

    def invite(self, venue_id: str, email: str, role: str, name: str):
        return self.call("POST", "/functions/v1/invite-member", {
            "venue_id": venue_id,
            "email": email,
            "role": role,
            "display_name": name or None,
        })


def parse_pairs(values: list[str]) -> dict[str, str]:
    out = {}
    for v in values:
        email, _, role = v.partition("=")
        email, role = email.strip().lower(), role.strip()
        if not EMAIL_RE.match(email) or role not in VENUE_ROLES:
            sys.exit(f"--role expects email=staff|supervisor|venue_manager, got {v!r}")
        out[email] = role
    return out


def _csv_safe(value: str) -> str:
    if value and value[0] in ("=", "+", "-", "@", "\t", "\r"):
        return "'" + value
    return value


def save_checkpoint(path, plan):
    fields = ["name", "email", "title", "role", "result", "organization_id", "venue_id"]
    # Keep the previous complete report readable if the next write is interrupted.
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", newline="", encoding="utf-8",
                                         dir=os.path.dirname(os.path.abspath(path)), delete=False) as report:
            temporary = report.name
            writer = csv.DictWriter(report, fieldnames=fields)
            writer.writeheader()
            for row in plan:
                safe_row = dict(row)
                safe_row["name"] = _csv_safe(str(safe_row.get("name", "")))
                safe_row["title"] = _csv_safe(str(safe_row.get("title", "")))
                writer.writerow(safe_row)
            report.flush()
            os.fsync(report.fileno())
        os.replace(temporary, path)
    finally:
        if temporary and os.path.exists(temporary):
            os.unlink(temporary)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("xlsx")
    ap.add_argument("--org-id", required=True)
    ap.add_argument("--venue-id", required=True)
    ap.add_argument("--role", action="append", default=[], help="email=role override (repeatable)")
    ap.add_argument("--exclude", action="append", default=[], help="email to skip (repeatable)")
    ap.add_argument("--out", default="staff-import-report.csv")
    ap.add_argument("--resume-from", help="prior report with successfully invited rows")
    ap.add_argument("--dry-run", action="store_true", help="show the plan; change nothing")
    args = ap.parse_args()

    for label, value in (("--org-id", args.org_id), ("--venue-id", args.venue_id)):
        if not UUID_RE.match(value):
            sys.exit(f"{label} must be a UUID")
    args.org_id = args.org_id.lower()
    args.venue_id = args.venue_id.lower()

    roles = parse_pairs(args.role)
    excluded = {e.strip().lower() for e in args.exclude}
    rows = read_rows(args.xlsx)
    unknown = (set(roles) | excluded) - {r["email"] for r in rows}
    if unknown:
        sys.exit(f"Not in the sheet: {', '.join(sorted(unknown))}")

    completed = set()
    if args.resume_from:
        with open(args.resume_from, newline="", encoding="utf-8") as previous:
            for row in csv.DictReader(previous):
                if (row.get("organization_id") == args.org_id
                        and row.get("venue_id") == args.venue_id
                        and row.get("result") == "invited"):
                    completed.add((row["email"], row["role"]))

    plan = []
    seen = set()
    for row in rows:
        email = row["email"]
        role = roles.get(email, "staff")
        result = ""
        if email in excluded:
            result = "skipped (excluded)"
        elif not EMAIL_RE.fullmatch(email) or len(email) > 254:
            result = "failed (invalid email)"
        elif email in seen:
            result = "skipped (duplicate)"
        elif (email, role) in completed:
            result = "invited"
        seen.add(email)
        plan.append({**row, "role": role, "result": result,
                     "organization_id": args.org_id, "venue_id": args.venue_id})

    pending = [row for row in plan if not row["result"]]
    print(f"{len(plan)} rows, {len(pending)} pending invitations.")
    for row in plan:
        print(f"  {row['result'] or 'send invite':<23} {row['role']:<14} {row['name']} <{row['email']}>")
    if args.dry_run:
        return int(any(row["result"].startswith("failed") for row in plan))

    if pending:
        url = os.environ.get("SUPABASE_URL", "").strip()
        key = os.environ.get("SUPABASE_ANON_KEY", "").strip()
        origin = urllib.parse.urlsplit(url)
        if (origin.scheme != "https" or not origin.hostname or origin.username is not None
                or origin.path not in ("", "/") or origin.query or origin.fragment or not key):
            sys.exit("Set SUPABASE_URL (https://...) and SUPABASE_ANON_KEY first.")
        if "\r" in key or "\n" in key:
            sys.exit("SUPABASE_ANON_KEY contains invalid newline characters.")
        token = (os.environ.get("SUPABASE_ACCESS_TOKEN", "") or getpass.getpass(
            "Signed-in manager's access token: ")).strip()
        if not token:
            sys.exit("No manager access token given.")
        if "\r" in token or "\n" in token:
            sys.exit("SUPABASE_ACCESS_TOKEN contains invalid newline characters.")
        api = Api(url, key, token)
        if api.venue_org(args.venue_id) != args.org_id:
            sys.exit("That venue does not belong to that organization or is inaccessible.")
        if input("Send invitation emails? Type YES: ") != "YES":
            sys.exit("Cancelled.")

    save_checkpoint(args.out, plan)
    if pending:
        stopped = False
        for row in pending:
            if stopped:
                row["result"] = "failed (remaining invitations deferred)"
                continue
            status, body = api.invite(args.venue_id, row["email"], row["role"], row["name"])
            if status == 200 and isinstance(body, dict) and body.get("ok") is True:
                row["result"] = "invited"
            else:
                error = body.get("error", "invite_failed") if isinstance(body, dict) else "invite_failed"
                row["result"] = f"failed ({status}: {error})"
                stopped = status in (0, 401, 429, 503)
            # A console record survives even if the report write below fails.
            print(f"  {row['result']:<23} {row['email']}", flush=True)
            save_checkpoint(args.out, plan)

        if stopped:
            save_checkpoint(args.out, plan)
    failures = sum(row["result"].startswith("failed") for row in plan)
    print(f"Done. {failures} failed. Report written to {args.out}")
    return int(failures > 0)


if __name__ == "__main__":
    sys.exit(main())
