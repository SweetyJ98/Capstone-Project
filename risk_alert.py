import argparse, os, sys
from datetime import date
import numpy as np, pandas as pd
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

OPEN_STATUS = ["Current", "In Grace Period", "Late (16-30 days)", "Late (31-120 days)"]
SEVERITY = {"Late (31-120 days)": 4, "Late (16-30 days)": 3, "In Grace Period": 2, "Current": 1}
NEEDED = ["loan_id", "customer_id", "state", "grade", "loan_status", "funded_amount", "installment", "pti", "issue_year"]

def load(path):
    df = pd.read_csv(path, low_memory=False)
    missing = [c for c in NEEDED if c not in df.columns]
    if missing:
        sys.exit(f"Input file is missing columns: {missing}")
    return df

def build_watchlist(df):
    open_loans = df[df["loan_status"].isin(OPEN_STATUS)].copy()
    open_loans["pti"] = pd.to_numeric(open_loans["pti"], errors="coerce")      # missing PTI never triggers the profile rule
    rule_late = open_loans["loan_status"].eq("Late (31-120 days)")
    rule_profile = open_loans["grade"].isin(list("EFG")) & (open_loans["pti"] > 0.15)
    wl = open_loans[rule_late | rule_profile].copy()
    wl["trigger"] = np.select([rule_late[wl.index] & rule_profile[wl.index], rule_late[wl.index]],
                              ["Both rules", "Late 31-120"], default="Grade E-G & PTI>15%")
    wl["severity"] = wl["loan_status"].map(SEVERITY)
    wl["severity_label"] = wl["severity"].map({4: "4-Critical", 3: "3-High", 2: "2-Elevated", 1: "1-Watch"})
    wl["amount_at_risk"] = wl["funded_amount"]
    wl = wl.sort_values(["severity", "amount_at_risk"], ascending=[False, False])
    cols = ["loan_id", "customer_id", "state", "grade", "loan_status", "trigger", "severity", "severity_label",
            "funded_amount", "installment", "pti", "amount_at_risk"]
    return open_loans, wl[cols]

def money(x):
    return f"${x:,.0f}"

def write_summary(df, open_loans, wl, out_dir):
    if wl.empty:
        with open(os.path.join(out_dir, "risk_summary.txt"), "w", encoding="utf-8") as f:
            f.write(f"RISK WATCHLIST SUMMARY | generated {date.today().isoformat()}\nNo open loans meet the high-risk rule in this file.\n")
        return wl.groupby("state").agg(loans=("loan_id", "size"), amount_at_risk=("amount_at_risk", "sum"))
    tot_amt = wl["amount_at_risk"].sum()
    by_state = wl.groupby("state").agg(loans=("loan_id", "size"), amount_at_risk=("amount_at_risk", "sum")).sort_values("amount_at_risk", ascending=False)
    by_grade = wl.groupby("grade").agg(loans=("loan_id", "size"), amount_at_risk=("amount_at_risk", "sum"))
    by_status = wl.groupby("loan_status").agg(loans=("loan_id", "size"), amount_at_risk=("amount_at_risk", "sum")).sort_values("amount_at_risk", ascending=False)
    deliq = open_loans[open_loans["loan_status"] != "Current"]
    deliq_rate = len(deliq) / len(open_loans) if len(open_loans) else float("nan")
    lines = []
    A = lines.append
    A(f"RISK WATCHLIST SUMMARY  |  generated {date.today().isoformat()}")
    A("=" * 70)
    A(f"Loans in file: {len(df):,} | open loans: {len(open_loans):,} | delinquent (open, not Current): {len(deliq):,} ({deliq_rate:.2%} delinquency rate)")
    A(f"Watchlist loans: {len(wl):,} | total amount at risk: {money(tot_amt)}")
    A(f"Rule: Late (31-120 days) OR (grade E/F/G AND PTI > 15%), open loans only")
    bad_pti = int((wl["pti"] > 1).sum())
    A(f"Data note: {bad_pti:,} watchlist loans have PTI above 100% (annual income below 12x the installment), so their reported income should be verified.\n")
    A("BY STATUS"); A(by_status.assign(amount_at_risk=by_status.amount_at_risk.map(money)).to_string()); A("")
    A("BY GRADE");  A(by_grade.assign(amount_at_risk=by_grade.amount_at_risk.map(money)).to_string()); A("")
    A("BY STATE (top 15 by amount at risk)")
    A(by_state.head(15).assign(amount_at_risk=by_state.head(15).amount_at_risk.map(money)).to_string()); A("")
    A("BY STATE (all states, CSV)")
    A("state,loans,amount_at_risk"); A("\n".join(f"{s},{int(r.loans)},{r.amount_at_risk:.0f}" for s, r in by_state.iterrows())); A("")
    top5 = by_state.head(5)
    prompt = (
        "You are a loan-operations analyst at a US consumer lender. Write a weekly delinquency alert for loan officers "
        "(max 120 words, plain English: 3 bullet points, one recommended action, then the one number to check first).\n"
        "Use ONLY the numbers below; do not invent figures or causes. Definitions: watchlist = open loans that are Late (31-120 days), "
        "or grade E/F/G with payment-to-income above 15%; amount at risk = funded amount of those loans.\n"
        f"- Open loans: {len(open_loans):,}; delinquency rate (delinquent / open): {deliq_rate:.2%}\n"
        f"- Watchlist: {len(wl):,} loans, {money(tot_amt)} at risk\n"
        "- By status: " + "; ".join(f"{s}: {int(r.loans):,} loans, {money(r.amount_at_risk)}" for s, r in by_status.iterrows()) + "\n"
        "- By grade: " + "; ".join(f"{g}: {int(r.loans):,} loans, {money(r.amount_at_risk)}" for g, r in by_grade.iterrows()) + "\n"
        "- Top 5 states by amount at risk: " + "; ".join(f"{s}: {int(r.loans):,} loans, {money(r.amount_at_risk)}" for s, r in top5.iterrows()) + "\n"
        "Do not mention customer names or IDs.")
    A("LLM PROMPT (copy everything between the lines)"); A("-" * 70); A(prompt); A("-" * 70)
    with open(os.path.join(out_dir, "risk_summary.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return by_state

def make_chart(by_state, out_dir):
    if by_state.empty:
        fig, ax = plt.subplots(figsize=(8, 3)); ax.text(0.5, 0.5, "No watchlist loans", ha="center"); ax.set_title("Watchlist amount at risk"); ax.set_xlabel("Amount at risk ($ millions)"); ax.set_ylabel("State")
        fig.savefig(os.path.join(out_dir, "risk_by_state.png"), dpi=130); plt.close(fig); return
    top = by_state.head(10).iloc[::-1]
    fig, ax = plt.subplots(figsize=(8, 5))
    ax.barh(top.index, top.amount_at_risk / 1e6, color="#2E6FBA")
    for i, v in enumerate(top.amount_at_risk / 1e6):
        ax.text(v + 0.01 * top.amount_at_risk.max() / 1e6, i, f"${v:,.2f}M", va="center", fontsize=8)
    ax.set_xlim(0, top.amount_at_risk.max() / 1e6 * 1.15)
    ax.set_title("Watchlist amount at risk: top 10 states", fontweight="bold")
    ax.set_xlabel("Amount at risk ($ millions, funded amount)"); ax.set_ylabel("State")
    fig.tight_layout(); fig.savefig(os.path.join(out_dir, "risk_by_state.png"), dpi=130); plt.close(fig)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("path", nargs="?", default="loans_clean.csv")
    ap.add_argument("--out", default=".")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    df = load(a.path)
    open_loans, wl = build_watchlist(df)
    wl.to_csv(os.path.join(a.out, "high_risk_watchlist.csv"), index=False)
    by_state = write_summary(df, open_loans, wl, a.out)
    make_chart(by_state, a.out)
    print(f"{len(wl):,} watchlist loans, {money(wl['amount_at_risk'].sum())} at risk -> files written to {os.path.abspath(a.out)}")

if __name__ == "__main__":
    main()
