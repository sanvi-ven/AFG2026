"""The signed copy of a quote a client approved online (quote_link_service).

Emailed to the client (BCC info@) when they approve, and downloadable from
the quote page and from the owner's estimate card. Built server-side with
fpdf2 because the client has no app session to build it in. It is a record
of what was agreed, not a copy of the app's estimate PDF: the picked options
and prices, the total, notes, terms, the typed name and drawn signature with
the time, and the policy they agreed to, appended in full.

fpdf2's built-in fonts are Latin-1 only, so text is folded to Latin-1
(smart quotes and dashes to plain ones; anything else becomes "?").
"""

from __future__ import annotations

import base64
import io
import re
from datetime import datetime
from typing import Any, Optional

from fpdf import FPDF

_FOLD = {"‘": "'", "’": "'", "“": '"', "”": '"', "–": "-", "—": "-",
         "…": "...", " ": " ", "•": "-", "™": "(TM)", "✓": "x"}

INK = (33, 37, 41)
MUTED = (108, 117, 125)
ACCENT = (46, 125, 50)
RULE = (222, 226, 230)


def _t(value: Any) -> str:
    text = "" if value is None else str(value)
    for k, v in _FOLD.items():
        text = text.replace(k, v)
    return text.encode("latin-1", "replace").decode("latin-1")


def money(value: Optional[float]) -> str:
    if value is None:
        return "Price on request"
    sign = "-" if value < 0 else ""
    return f"{sign}${abs(value):,.2f}"


class _Pdf(FPDF):
    def __init__(self, footer_text: str):
        super().__init__(format="Letter")
        self._footer_text = footer_text
        self.set_auto_page_break(True, margin=18)
        self.set_margins(18, 16, 18)

    def footer(self):
        self.set_y(-12)
        self.set_font("Helvetica", size=7.5)
        self.set_text_color(*MUTED)
        self.cell(0, 5, _t(f"{self._footer_text}  |  Page {self.page_no()}"), align="C")


def _logo(doc: dict) -> Optional[io.BytesIO]:
    raw = doc.get("logoBase64") or ""
    if not raw:
        return None
    try:
        data = base64.b64decode(raw.split(",", 1)[-1])
        return io.BytesIO(data) if data else None
    except (ValueError, TypeError):
        return None


def _heading(pdf: _Pdf, text: str) -> None:
    pdf.ln(3)
    pdf.set_font("Helvetica", "B", 11)
    pdf.set_text_color(*INK)
    pdf.cell(0, 6, _t(text), new_x="LMARGIN", new_y="NEXT")
    pdf.set_draw_color(*RULE)
    pdf.line(pdf.l_margin, pdf.get_y(), pdf.w - pdf.r_margin, pdf.get_y())
    pdf.ln(2)


def _row(pdf: _Pdf, name: str, amount: str, detail: str = "", bold: bool = False, color=INK) -> None:
    name_w = pdf.w - pdf.l_margin - pdf.r_margin - 40
    pdf.set_font("Helvetica", "B" if bold else "", 10)
    pdf.set_text_color(*color)
    lines = pdf.multi_cell(name_w, 5.5, _t(name), dry_run=True, output="LINES")
    if pdf.get_y() + 5.5 * len(lines) > pdf.page_break_trigger:
        pdf.add_page()
    y = pdf.get_y()
    pdf.multi_cell(name_w, 5.5, _t(name), new_x="LMARGIN", new_y="NEXT")
    end_y = pdf.get_y()
    pdf.set_xy(pdf.l_margin + name_w, y)
    pdf.cell(40, 5.5, _t(amount), align="R")
    pdf.set_y(end_y)
    if detail:
        pdf.set_font("Helvetica", size=8.5)
        pdf.set_text_color(*MUTED)
        pdf.multi_cell(name_w, 4.2, _t(detail), new_x="LMARGIN", new_y="NEXT")
    pdf.ln(1.2)


def _paragraphs(pdf: _Pdf, text: str, size: float = 9.5) -> None:
    pdf.set_font("Helvetica", size=size)
    pdf.set_text_color(*INK)
    pdf.multi_cell(0, 4.8, _t(text.strip()), new_x="LMARGIN", new_y="NEXT")


def _policy(pdf: _Pdf, title: str, content: str) -> None:
    """legal_documents' tiny markup: # title, ## heading, - bullet, **bold**"""
    pdf.add_page()
    pdf.set_font("Helvetica", "B", 14)
    pdf.set_text_color(*INK)
    pdf.multi_cell(0, 7, _t(title), new_x="LMARGIN", new_y="NEXT")
    pdf.ln(2)
    for raw in content.replace("\r\n", "\n").split("\n"):
        line = raw.strip()
        if not line:
            pdf.ln(1.5)
            continue
        if line.startswith("# "):
            continue  # the document's own title, already printed
        if line.startswith("## "):
            pdf.ln(1.5)
            pdf.set_font("Helvetica", "B", 10.5)
            pdf.multi_cell(0, 5.5, _t(line[3:]), new_x="LMARGIN", new_y="NEXT")
            continue
        bullet = line.startswith("- ")
        text = line[2:] if bullet else line
        pdf.set_font("Helvetica", size=9)
        if bullet:
            pdf.set_x(pdf.l_margin + 4)
            text = "- " + text
        pdf.multi_cell(0, 4.6, _t(re.sub(r"\*\*(.+?)\*\*", r"\1", text)), markdown=False,
                       new_x="LMARGIN", new_y="NEXT")


def build(doc: dict) -> bytes:
    """doc: business{name,address,phone,email}, logoBase64, number, client{name,address},
    lines[{name,description,price}], subtotal, discountLabel, discountAmount, total,
    uponRequest, totalNote, depositText, notes, terms, approval{name, at (aware datetime),
    signaturePng (base64), agreedToPolicy, ip}, policy{title, content} | None"""
    business = doc.get("business") or {}
    approval = doc.get("approval") or {}
    pdf = _Pdf(f"{business.get('name', '')} - {doc.get('number', '')} - approved online")
    pdf.add_page()

    logo = _logo(doc)
    top = pdf.get_y()
    if logo is not None:
        try:
            pdf.image(logo, x=pdf.l_margin, y=top, h=16)
            pdf.set_xy(pdf.l_margin + 30, top)
        except Exception:
            pass
    pdf.set_font("Helvetica", "B", 16)
    pdf.set_text_color(*INK)
    pdf.cell(0, 8, _t(business.get("name") or "Quote"), new_x="LMARGIN", new_y="NEXT")
    pdf.set_font("Helvetica", size=9)
    pdf.set_text_color(*MUTED)
    contact = "  |  ".join(x for x in [business.get("address"), business.get("phone"), business.get("email")] if x)
    if contact:
        if logo is not None:
            pdf.set_x(pdf.l_margin + 30)
        pdf.cell(0, 5, _t(contact), new_x="LMARGIN", new_y="NEXT")
    pdf.set_y(max(pdf.get_y(), top + 18))

    pdf.ln(3)
    pdf.set_fill_color(232, 245, 233)
    pdf.set_text_color(*ACCENT)
    pdf.set_font("Helvetica", "B", 12)
    pdf.cell(0, 9, _t(f"  Approved quote {doc.get('number', '')}"), fill=True, new_x="LMARGIN", new_y="NEXT")
    pdf.ln(2)
    client = doc.get("client") or {}
    pdf.set_text_color(*INK)
    pdf.set_font("Helvetica", "B", 10)
    pdf.cell(0, 5.5, _t(client.get("name") or ""), new_x="LMARGIN", new_y="NEXT")
    if client.get("address"):
        pdf.set_font("Helvetica", size=9.5)
        pdf.cell(0, 5, _t(client["address"]), new_x="LMARGIN", new_y="NEXT")

    _heading(pdf, "What you approved")
    for line in doc.get("lines") or []:
        _row(pdf, line.get("name", ""), money(line.get("price")), line.get("description") or "")
    pdf.set_draw_color(*RULE)
    pdf.line(pdf.l_margin, pdf.get_y(), pdf.w - pdf.r_margin, pdf.get_y())
    pdf.ln(1.5)
    if doc.get("discountAmount"):
        _row(pdf, "Subtotal", money(doc.get("subtotal")))
        _row(pdf, doc.get("discountLabel") or "Discount", money(-float(doc["discountAmount"])), color=ACCENT)
    total_label = "Total" + (" (plus items priced on request)" if doc.get("uponRequest") else "")
    _row(pdf, total_label, money(doc.get("total")), bold=True)
    for extra in [doc.get("totalNote"), doc.get("depositText")]:
        if extra:
            pdf.set_font("Helvetica", size=9)
            pdf.set_text_color(*MUTED)
            pdf.multi_cell(0, 4.6, _t(extra), new_x="LMARGIN", new_y="NEXT")

    if doc.get("notes"):
        _heading(pdf, "Notes")
        _paragraphs(pdf, doc["notes"])
    if doc.get("terms"):
        _heading(pdf, "Terms")
        _paragraphs(pdf, doc["terms"])

    _heading(pdf, "Approval")
    at: Optional[datetime] = approval.get("at")
    when = at.strftime("%B %-d, %Y at %-I:%M %p %Z") if at else ""
    pdf.set_font("Helvetica", size=10)
    pdf.set_text_color(*INK)
    pdf.multi_cell(0, 5.2, _t(f"Approved online by {approval.get('name', '')} on {when}."),
                   new_x="LMARGIN", new_y="NEXT")
    policy = doc.get("policy")
    if policy and approval.get("agreedToPolicy"):
        pdf.multi_cell(0, 5.2, _t(f"Agreed to the {policy.get('title', 'policy')} (attached)."),
                       new_x="LMARGIN", new_y="NEXT")
    signature = approval.get("signaturePng")
    pdf.ln(2)
    if signature:
        try:
            pdf.image(io.BytesIO(base64.b64decode(signature)), x=pdf.l_margin, w=70)
        except Exception:
            pass
    pdf.set_font("Helvetica", "I", 13)
    pdf.cell(0, 8, _t(approval.get("name", "")), new_x="LMARGIN", new_y="NEXT")
    pdf.set_draw_color(*INK)
    pdf.line(pdf.l_margin, pdf.get_y(), pdf.l_margin + 80, pdf.get_y())
    pdf.ln(1.5)
    pdf.set_font("Helvetica", size=7.5)
    pdf.set_text_color(*MUTED)
    record = "Signed electronically. Typed name" + (" and drawn signature" if signature else "") + \
        " captured on the online quote page"
    if approval.get("ip"):
        record += f" from IP {approval['ip']}"
    pdf.multi_cell(0, 4, _t(record + "."), new_x="LMARGIN", new_y="NEXT")

    if policy and policy.get("content"):
        _policy(pdf, policy.get("title") or "Policy", policy["content"])

    return bytes(pdf.output())
