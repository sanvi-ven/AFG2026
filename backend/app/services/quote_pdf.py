"""The signed copy of a quote a client approved online (quote_link_service).

It is the app's normal estimate PDF (frontend estimate_pdf_service.dart +
estimate_fall_cleanup_pdf.dart + pdf_layout_helpers.dart), rebuilt here
with fpdf2 because the client has no app session to build it in, plus a
"Client Approval" section (signature, name, date and time, how they signed,
the policy they agreed to). The app's own Download PDF adds the same section
to an estimate approved online, so the owner's copy and the client's match.
Measurements are in points, as in the Dart layout; keep the two in step.

fpdf2's built-in fonts are Latin-1 only, so text is folded to Latin-1
(smart quotes and dashes to plain ones; anything else becomes "?").
"""

from __future__ import annotations

import base64
import io
from typing import Any, Optional

from fpdf import FPDF

_FOLD = {"‘": "'", "’": "'", "“": '"', "”": '"', "–": "-", "—": "-",
         "…": "...", " ": " ", "•": "-", "™": "(TM)", "✓": "x", "×": "x"}

ACCENT = (46, 83, 57)          # PdfLayoutHelpers.accentColor 0xFF2E5339
STRIPE = (243, 246, 243)       # 0xFFF3F6F3
GREY300 = (224, 224, 224)
GREY400 = (189, 189, 189)
GREY700 = (97, 97, 97)
BLACK = (0, 0, 0)
WHITE = (255, 255, 255)
STAMP = (26, 128, 51)          # PdfColor(0.1, 0.5, 0.2) at 25%

MARGIN = 28
FOOTER_SPACE = 26


def _t(value: Any) -> str:
    text = "" if value is None else str(value)
    for k, v in _FOLD.items():
        text = text.replace(k, v)
    return text.encode("latin-1", "replace").decode("latin-1")


def money(value: Optional[float]) -> str:
    if value is None:
        return "Upon Request"
    sign = "-" if value < 0 else ""
    return f"{sign}${abs(value):,.2f}"


def _lh(size: float, spacing: float = 0) -> float:
    return size * 1.2 + spacing


class _Pdf(FPDF):
    def __init__(self, business: dict, stamp: Optional[str]):
        super().__init__(unit="pt", format="letter")
        self.business = business
        self.stamp = stamp
        self.set_margins(MARGIN, MARGIN, MARGIN)
        self.c_margin = 0  # text boxes measure exactly, as in the Dart layout
        self.set_auto_page_break(True, margin=MARGIN + FOOTER_SPACE)
        self.set_creator("Anchor")

    @property
    def content_w(self) -> float:
        return self.w - self.l_margin - self.r_margin

    def header(self):
        # the translucent diagonal status stamp, under the page's content
        if not self.stamp:
            return
        with self.local_context(fill_opacity=0.25, text_color=STAMP):
            self.set_font("Helvetica", "B", 90)
            width = self.get_string_width(self.stamp)
            cx, cy = self.w / 2, self.h / 2
            with self.rotation(angle=28.6, x=cx, y=cy):
                self.text(cx - width / 2, cy + 30, self.stamp)
        self.set_text_color(*BLACK)

    def footer(self):
        y = self.h - MARGIN - 14
        self.set_draw_color(*GREY300)
        self.set_line_width(0.5)
        self.line(self.l_margin, y, self.w - self.r_margin, y)
        self.set_font("Helvetica", size=9)
        self.set_text_color(*GREY700)
        self.set_xy(self.l_margin, y + 4)
        self.cell(self.content_w / 3, 11, "Thank you for your business!")
        contact = "   " + chr(183) + "   "
        contact = contact.join(x for x in [self.business.get("phone"), self.business.get("email")] if x)
        self.set_xy(self.l_margin, y + 4)
        self.cell(self.content_w, 11, _t(contact), align="C")
        self.set_xy(self.l_margin, y + 4)
        self.cell(self.content_w, 11, f"Page {self.page_no()} of {{nb}}", align="R")
        self.set_text_color(*BLACK)

    # ---- helpers ----

    def text_height(self, width: float, text: str, size: float, style: str = "", spacing: float = 0) -> float:
        if not text:
            return 0
        self.set_font("Helvetica", style, size)
        lines = self.multi_cell(width, _lh(size, spacing), _t(text), dry_run=True, output="LINES")
        return len(lines) * _lh(size, spacing)

    def text_at(self, x: float, y: float, width: float, text: str, size: float, style: str = "",
                color=BLACK, align: str = "L", spacing: float = 0, markdown: bool = False) -> float:
        """multi-line text box at (x, y); returns its height"""
        if not text:
            return 0
        self.set_font("Helvetica", style, size)
        self.set_text_color(*color)
        self.set_xy(x, y)
        self.multi_cell(width, _lh(size, spacing), _t(text), align=align, markdown=markdown,
                        new_x="LEFT", new_y="NEXT")
        self.set_text_color(*BLACK)
        return self.get_y() - y

    def keep(self, height: float) -> None:
        """start a new page unless `height` fits on this one"""
        if self.get_y() + height > self.page_break_trigger:
            self.add_page()


def _logo(doc: dict) -> Optional[io.BytesIO]:
    raw = doc.get("logoBase64") or ""
    if not raw:
        return None
    try:
        data = base64.b64decode(raw.split(",", 1)[-1])
        return io.BytesIO(data) if data else None
    except (ValueError, TypeError):
        return None


# ---------- the estimate (PdfLayoutHelpers / EstimatePdfService) ----------

def _letterhead(pdf: _Pdf, doc: dict) -> None:
    business = doc.get("business") or {}
    top = pdf.get_y()
    x = pdf.l_margin
    logo = _logo(doc)
    if logo is not None:
        try:
            pdf.image(logo, x=x, y=top, w=72, h=72, keep_aspect_ratio=True)
            x += 88
        except Exception:
            pass
    width = pdf.w - pdf.r_margin - x
    y = top
    y += pdf.text_at(x, y, width, business.get("name") or "Business Name", 20, "B", ACCENT)
    y += 4
    y += pdf.text_at(x, y, width, business.get("address") or "Business address unavailable", 10)
    contact = ("   " + chr(183) + "   ").join(v for v in [business.get("phone"), business.get("email")] if v)
    y += pdf.text_at(x, y, width, contact, 10)
    pdf.set_y(max(y, top + (72 if logo is not None else 0)))


def _info_row(pdf: _Pdf, doc: dict) -> None:
    top = pdf.get_y()
    half = pdf.content_w / 2
    y = top + pdf.text_at(pdf.l_margin, top, half, "BILL TO", 10, "B", ACCENT) + 4
    for line in doc.get("billTo") or []:
        y += pdf.text_at(pdf.l_margin, y, half, line, 11)
    left_end = y
    y = top
    for line in [f"Estimate #: {doc.get('number', '')}", f"Issued: {doc.get('issued', '')}",
                 f"Valid until: {doc.get('validUntil', '')}", f"Status: {doc.get('status', '')}"]:
        y += pdf.text_at(pdf.l_margin + half, y, half, line, 12, align="R")
    pdf.set_y(max(left_end, y))


def _items_table(pdf: _Pdf, headers: tuple[str, str], rows: list[dict]) -> None:
    """PdfLayoutHelpers.buildItemsTable: accent header, striped rows, 85pt Amount column"""
    amount_w = 85
    name_w = pdf.content_w - amount_w
    pad_x, pad_y = 8, 6
    x0 = pdf.l_margin
    pdf.set_draw_color(*GREY300)
    pdf.set_line_width(0.5)

    head_h = _lh(11) + 2 * pad_y
    pdf.keep(head_h + 30)
    y = pdf.get_y()
    pdf.set_fill_color(*ACCENT)
    pdf.rect(x0, y, pdf.content_w, head_h, style="DF")
    pdf.text_at(x0 + pad_x, y + pad_y, name_w - 2 * pad_x, headers[0], 11, "B", WHITE)
    pdf.text_at(x0 + name_w + pad_x, y + pad_y, amount_w - 2 * pad_x, headers[1], 11, "B", WHITE, "R")
    pdf.line(x0 + name_w, y, x0 + name_w, y + head_h)
    pdf.set_y(y + head_h)

    for i, row in enumerate(rows):
        reg_h = _lh(7.5) if row.get("regular") else 0
        h = max(pdf.text_height(name_w - 2 * pad_x, row["text"], 10),
                pdf.text_height(amount_w - 2 * pad_x, row["amount"], 10) + reg_h) + 2 * pad_y
        pdf.keep(h)
        y = pdf.get_y()
        if i % 2 == 1:
            pdf.set_fill_color(*STRIPE)
            pdf.rect(x0, y, pdf.content_w, h, style="F")
        pdf.set_draw_color(*GREY300)
        pdf.rect(x0, y, pdf.content_w, h)
        pdf.line(x0 + name_w, y, x0 + name_w, y + h)
        pdf.text_at(x0 + pad_x, y + pad_y, name_w - 2 * pad_x, row["text"], 10)
        ah = pdf.text_at(x0 + name_w + pad_x, y + pad_y, amount_w - 2 * pad_x, row["amount"], 10,
                         "B" if reg_h else "", align="R")
        if reg_h:  # the regular price, small, under the cash price
            pdf.text_at(x0 + name_w + pad_x, y + pad_y + ah, amount_w - 2 * pad_x, row["regular"], 7.5,
                        color=GREY700, align="R")
        pdf.set_y(y + h)


def _total_box(pdf: _Pdf, lines: list[tuple[str, float, str]]) -> None:
    """right-aligned box with an accent border; lines are (text, size, style)"""
    pad_x, pad_y = 14, 10
    widths = []
    for text, size, style in lines:
        pdf.set_font("Helvetica", style, size)
        widths.append(pdf.get_string_width(_t(text)))
    box_w = max(widths) + 2 * pad_x + 2
    box_h = sum(_lh(size) for _, size, _ in lines) + 2 * pad_y
    pdf.keep(box_h)
    x, y = pdf.w - pdf.r_margin - box_w, pdf.get_y()
    pdf.set_draw_color(*ACCENT)
    pdf.set_line_width(1)
    pdf.rect(x, y, box_w, box_h, style="D", round_corners=True, corner_radius=4)
    pdf.set_line_width(0.5)
    cy = y + pad_y
    for text, size, style in lines:
        cy += pdf.text_at(x + pad_x, cy, box_w - 2 * pad_x, text, size, style, align="R")
    pdf.set_y(y + box_h)


def _standard_body(pdf: _Pdf, doc: dict) -> None:
    # several properties: a table each (PdfLayoutHelpers.lineItems)
    for i, group in enumerate(doc.get("itemGroups") or []):
        if i:
            pdf.ln(14)
        pdf.keep(_lh(12) + 4 + 60)
        y = pdf.get_y()
        pdf.set_y(y + pdf.text_at(pdf.l_margin, y, pdf.content_w, group["label"], 12, "B", ACCENT) + 4)
        _items_table(pdf, ("Line Item", "Amount"), group["items"])
        if group.get("subtotal") is not None:
            y = pdf.get_y() + 4
            pdf.set_y(y + pdf.text_at(pdf.l_margin, y, pdf.content_w, f"Subtotal: {money(group['subtotal'])}", 10,
                                      align="R"))
    if not doc.get("itemGroups"):
        _items_table(pdf, ("Line Item", "Amount"), doc.get("items") or [])
    pdf.ln(14)
    lines: list[tuple[str, float, str]] = []
    if doc.get("discountAmount"):
        lines.append((f"Subtotal: {money(doc.get('subtotal'))}", 11, ""))
        lines.append((f"{doc.get('discountLabel') or 'Discount'}: -{money(doc['discountAmount'])}", 11, ""))
    cd = doc.get("cashDiscount")
    if cd:
        lines.append((f"Regular total: {money(cd['regular'])}", 9.5, ""))
        lines.append((f"{cd['label']}: -{money(cd['amount'])}", 9.5, ""))
    lines.append((f"Total: {money(doc.get('total'))}", 14, "B"))
    if doc.get("depositText"):
        lines.append((doc["depositText"], 11, ""))
    _total_box(pdf, lines)


# ---------- fall cleanup (EstimateFallCleanupPdf) ----------

def _section_heading(pdf: _Pdf, title: str, hint: str) -> None:
    y = pdf.get_y()
    pdf.set_font("Helvetica", "B", 12)
    pdf.set_text_color(*ACCENT)
    pdf.set_xy(pdf.l_margin, y)
    pdf.cell(pdf.get_string_width(title) + 1, _lh(12), _t(title))
    if hint:
        hint_x = pdf.l_margin + pdf.get_string_width(_t(title)) + 8  # still the 12pt bold font
        pdf.set_font("Helvetica", size=9)
        pdf.set_text_color(*GREY700)
        pdf.set_xy(hint_x, y + 3)
        pdf.cell(0, _lh(9), _t(hint))
    pdf.set_text_color(*BLACK)
    pdf.set_y(y + _lh(12) + 6)


def _check_circle(pdf: _Pdf, x: float, y: float, d: float = 11) -> None:
    pdf.set_fill_color(*WHITE)
    pdf.ellipse(x, y, d, d, style="F")
    pdf.set_draw_color(*ACCENT)
    pdf.set_line_width(1.3)
    s = d / 16
    pdf.polyline([(x + 4.4 * s, y + 8.3 * s), (x + 7 * s, y + 10.8 * s), (x + 11.7 * s, y + 5.6 * s)])
    pdf.set_line_width(0.5)


def _check_box(pdf: _Pdf, x: float, y: float, checked: bool, d: float = 10) -> None:
    if checked:
        pdf.set_fill_color(*ACCENT)
        pdf.set_draw_color(*ACCENT)
        pdf.rect(x, y, d, d, style="DF", round_corners=True, corner_radius=1.5)
        pdf.set_draw_color(*WHITE)
        pdf.set_line_width(1.2)
        s = d / 14
        pdf.polyline([(x + 3.4 * s, y + 7.2 * s), (x + 6 * s, y + 9.7 * s), (x + 10.6 * s, y + 4.5 * s)])
        pdf.set_line_width(0.5)
    else:
        pdf.set_fill_color(*WHITE)
        pdf.set_draw_color(85, 85, 85)
        pdf.set_line_width(0.7)
        pdf.rect(x, y, d, d, style="DF", round_corners=True, corner_radius=1.5)
        pdf.set_line_width(0.5)


def _card_row(pdf: _Pdf, group: dict) -> None:
    """equal-width cards, every card as tall as the tallest, kept on one page"""
    options = group.get("options") or []
    if not options:
        return
    gap = 10
    n = len(options)
    col_w = (pdf.content_w - gap * (n - 1)) / n
    pad_x = 8

    def name_w(opt: dict) -> float:
        pdf.set_font("Helvetica", "B", 10)
        w = col_w - 2 * pad_x - pdf.get_string_width(_t(opt["price"])) - 6
        return w - (16 if opt.get("selected") else 0)

    head_h = max(pdf.text_height(name_w(o), o["name"], 10, "B") for o in options) + 14
    if any(o.get("regular") for o in options):
        head_h = max(head_h, _lh(10) + _lh(7.5) + 12)
    body_h = max(pdf.text_height(col_w - 2 * pad_x, o.get("description", ""), 9, spacing=1.5)
                 for o in options) + 16
    pdf.keep(_lh(12) + 6 + head_h + body_h)
    _section_heading(pdf, group.get("title", ""), group.get("hint", ""))
    y = pdf.get_y()
    for i, opt in enumerate(options):
        x = pdf.l_margin + i * (col_w + gap)
        selected = bool(opt.get("selected"))
        if selected:
            pdf.set_fill_color(*ACCENT)
            pdf.rect(x, y, col_w, head_h, style="F")
        # header/body divider, then the card outline on top
        pdf.set_draw_color(*(ACCENT if selected else GREY300))
        pdf.set_line_width(0.8)
        pdf.line(x, y + head_h, x + col_w, y + head_h)
        pdf.set_draw_color(*(ACCENT if selected else GREY400))
        pdf.set_line_width(1.5 if selected else 0.8)
        pdf.rect(x, y, col_w, head_h + body_h)
        pdf.set_line_width(0.5)
        color = WHITE if selected else BLACK
        tx = x + pad_x
        if selected:
            _check_circle(pdf, tx, y + (head_h - 11) / 2)
            tx += 16
        nw = name_w(opt)
        name_h = pdf.text_height(nw, opt["name"], 10, "B")
        pdf.text_at(tx, y + (head_h - name_h) / 2, nw, opt["name"], 10, "B", color)
        reg = opt.get("regular")
        py = y + (head_h - _lh(10) - (_lh(7.5) if reg else 0)) / 2
        pdf.text_at(x + col_w - pad_x - 80, py, 80, opt["price"], 10, "B", color, "R")
        if reg:
            pdf.text_at(x + col_w - pad_x - 80, py + _lh(10), 80, reg, 7.5, "", WHITE if selected else GREY700, "R")
        pdf.text_at(x + pad_x, y + head_h + 7, col_w - 2 * pad_x, opt.get("description", ""), 9, spacing=1.5)
    pdf.set_y(y + head_h + body_h)


def _extras_table(pdf: _Pdf, extras: list[dict], title: str = "Optional Extras", hint: str = "Add any",
                  header: str = "Extra") -> None:
    amount_w = 85
    name_w = pdf.content_w - amount_w
    pad_x, pad_y = 8, 6
    text_w = name_w - 2 * pad_x - 18
    head_h = _lh(11) + 2 * pad_y
    heights = [pdf.text_height(text_w, e["name"], 10, "B") + 2
               + pdf.text_height(text_w, e.get("description", ""), 9) + 2 * pad_y for e in extras]
    pdf.keep(_lh(12) + 6 + head_h + sum(heights))
    _section_heading(pdf, title, hint)
    x0, y = pdf.l_margin, pdf.get_y()
    pdf.set_fill_color(*ACCENT)
    pdf.set_draw_color(*GREY300)
    pdf.rect(x0, y, pdf.content_w, head_h, style="DF")
    pdf.text_at(x0 + pad_x, y + pad_y, name_w, header, 11, "B", WHITE)
    pdf.text_at(x0 + name_w + pad_x, y + pad_y, amount_w - 2 * pad_x, "Amount", 11, "B", WHITE, "R")
    y += head_h
    for i, (extra, h) in enumerate(zip(extras, heights)):
        if i % 2 == 1:
            pdf.set_fill_color(*STRIPE)
            pdf.rect(x0, y, pdf.content_w, h, style="F")
        pdf.set_draw_color(*GREY300)
        pdf.rect(x0, y, pdf.content_w, h)
        pdf.line(x0 + name_w, y, x0 + name_w, y + h)
        _check_box(pdf, x0 + pad_x, y + pad_y + 1, bool(extra.get("checked")))
        ty = y + pad_y
        ty += pdf.text_at(x0 + pad_x + 18, ty, text_w, extra["name"], 10, "B") + 2
        pdf.text_at(x0 + pad_x + 18, ty, text_w, extra.get("description", ""), 9)
        reg = extra.get("regular")
        py = y + (h - _lh(10) - (_lh(7.5) if reg else 0)) / 2
        pdf.text_at(x0 + name_w + pad_x, py, amount_w - 2 * pad_x, extra["price"], 10,
                    "B" if extra.get("checked") else "", align="R")
        if reg:
            pdf.text_at(x0 + name_w + pad_x, py + _lh(10), amount_w - 2 * pad_x, reg, 7.5,
                        color=GREY700, align="R")
        y += h
    pdf.set_y(y)


def _fall_cleanup_body(pdf: _Pdf, doc: dict) -> None:
    fc = doc.get("fallCleanup") or {}
    for group in fc.get("cards") or []:
        _card_row(pdf, group)
        pdf.ln(16)
    tables = fc.get("tables")
    if tables is None:
        tables = [{"rows": fc.get("extras") or []}]
    for i, table in enumerate(tables):
        if not table.get("rows"):
            continue
        if i:
            pdf.ln(16)
        _extras_table(pdf, table["rows"], table.get("title", "Optional Extras"), table.get("hint", "Add any"),
                      table.get("header", "Extra"))
    if doc.get("items"):
        pdf.ln(16)
        pdf.keep(_lh(12) + 6 + 60)
        _section_heading(pdf, fc.get("itemsTitle") or "Additional Work", fc.get("itemsHint") or "")
        _items_table(pdf, ("Line Item", "Amount"), doc["items"])
    pdf.ln(14)
    breakdown = fc.get("breakdown") or []
    box_lines = [(fc.get("totalText") or "", 14, "B")] + ([(fc["visitText"], 10, "")] if fc.get("visitText") else [])
    pdf.keep(len(breakdown) * (_lh(10) + 3) + 10 + 60)
    x = pdf.w - pdf.r_margin - 230
    for label, amount in breakdown:
        y = pdf.get_y()
        pdf.text_at(x, y, 150, label, 10)
        pdf.text_at(x + 150, y, 80, amount, 10, align="R")
        pdf.set_y(y + max(pdf.text_height(150, label, 10), _lh(10)) + 3)
    pdf.ln(10)
    _total_box(pdf, box_lines)


# ---------- shared tail ----------

def _notes_terms(pdf: _Pdf, doc: dict) -> None:
    for title, key, gap in (("Notes", "notes", 16), ("Terms", "terms", 12)):
        text = (doc.get(key) or "").strip()
        if not text:
            continue
        pdf.ln(gap)
        pdf.keep(_lh(12) * 3)
        y = pdf.get_y()
        y += pdf.text_at(pdf.l_margin, y, pdf.content_w, title, 12, "B", ACCENT)
        pdf.text_at(pdf.l_margin, y, pdf.content_w, text, 12)


def approval_block(pdf: _Pdf, approval: dict) -> None:
    """Client Approval: the signature over a line, with who, when and how"""
    if not approval:
        return
    pdf.ln(18)
    sig_w, sig_h = 220, 62
    pad = 12
    details = [
        ("Signed by", approval.get("name") or ""),
        ("Date", approval.get("date") or ""),
        ("Time", approval.get("time") or ""),
        ("Method", approval.get("methodText") or ""),
    ]
    if approval.get("policyText"):
        details.append(("Agreed to", approval["policyText"]))
    right_w = pdf.content_w - 2 * pad - sig_w - 20
    right_h = sum(max(_lh(10), pdf.text_height(right_w - 62, v, 10)) + 2 for _, v in details)
    record = approval.get("recordText") or ""
    record_h = pdf.text_height(pdf.content_w - 2 * pad, record, 8)
    box_h = 2 * pad + max(sig_h + 16, right_h) + 8 + record_h
    pdf.keep(_lh(12) + 6 + box_h)
    y = pdf.get_y()
    y += pdf.text_at(pdf.l_margin, y, pdf.content_w, "Client Approval", 12, "B", ACCENT) + 6
    x0 = pdf.l_margin
    pdf.set_draw_color(*GREY300)
    pdf.set_line_width(0.8)
    pdf.rect(x0, y, pdf.content_w, box_h, style="D", round_corners=True, corner_radius=4)
    pdf.set_line_width(0.5)

    sx, sy = x0 + pad, y + pad
    signature = approval.get("signaturePng")
    drawn = False
    if signature:
        try:
            pdf.image(io.BytesIO(base64.b64decode(signature)), x=sx, y=sy, w=sig_w, h=sig_h,
                      keep_aspect_ratio=True)
            drawn = True
        except Exception:
            drawn = False
    if not drawn:  # a typed name with no image: write it out
        pdf.text_at(sx, sy + sig_h - _lh(22) - 4, sig_w, approval.get("name") or "", 22, "I")
    pdf.set_draw_color(*BLACK)
    pdf.set_line_width(0.7)
    pdf.line(sx, sy + sig_h + 2, sx + sig_w, sy + sig_h + 2)
    pdf.set_line_width(0.5)
    pdf.text_at(sx, sy + sig_h + 5, sig_w, "Client signature", 8, color=GREY700)

    rx = sx + sig_w + 20
    ry = sy
    for label, value in details:
        pdf.text_at(rx, ry, 60, label, 10, "B", GREY700)
        h = pdf.text_at(rx + 62, ry, right_w - 62, value, 10)
        ry += max(_lh(10), h) + 2
    pdf.text_at(x0 + pad, y + box_h - pad - record_h, pdf.content_w - 2 * pad, record, 8, color=GREY700)
    pdf.set_y(y + box_h)


def _policy(pdf: _Pdf, content: str) -> None:
    """PdfLayoutHelpers.buildMarkup over LegalDocument.splitBlocks"""
    pdf.stamp = None
    pdf.add_page()
    blocks: list[str] = []
    current: list[str] = []
    kind = None
    for line in content.replace("\r\n", "\n").split("\n"):
        stripped = line.lstrip()
        if not stripped:
            if current:
                blocks.append("\n".join(current))
            current, kind = [], None
            continue
        k = "heading" if stripped.startswith("#") else "bullet" if stripped.startswith("- ") else "text"
        if (k == "heading" or k != kind) and current:
            blocks.append("\n".join(current))
            current = []
        current.append(line)
        kind = k
        if k == "heading":
            blocks.append("\n".join(current))
            current, kind = [], None
    if current:
        blocks.append("\n".join(current))

    w = pdf.content_w
    for block in blocks:
        text = block.strip()
        if not text:
            continue
        if text.startswith("# "):
            pdf.set_y(pdf.get_y() + pdf.text_at(pdf.l_margin, pdf.get_y(), w, text[2:].strip(), 16, "B", ACCENT) + 10)
            continue
        if text.startswith("## "):
            pdf.ln(10)
            pdf.keep(_lh(12) + 30)
            pdf.set_y(pdf.get_y() + pdf.text_at(pdf.l_margin, pdf.get_y(), w, text[3:].strip(), 12, "B", ACCENT) + 4)
            continue
        lines = text.split("\n")
        if all(l.lstrip().startswith("- ") for l in lines):
            for l in lines:
                item = l.lstrip()[2:].strip()
                pdf.keep(_lh(10))
                y = pdf.get_y()
                pdf.set_fill_color(*BLACK)
                pdf.ellipse(pdf.l_margin + 4, y + 4.5, 3, 3, style="F")
                h = pdf.text_at(pdf.l_margin + 14, y, w - 14, item, 10, markdown="**" in item)
                pdf.set_y(y + h + 3)
            pdf.ln(4)
            continue
        pdf.text_at(pdf.l_margin, pdf.get_y(), w, text, 10, markdown="**" in text)
        pdf.set_y(pdf.get_y() + 6)


def _summary_page(pdf: _Pdf, summary: dict) -> None:
    """the first page when several properties were approved together: each
    one and its price (EstimatePdfService._addSummary). summary: title,
    count, issued, billTo[str], label, total, regular (or None),
    rows[{text, amount, regular}]"""
    pdf.add_page()
    _letterhead(pdf, summary)
    pdf.ln(18)
    pdf.set_y(pdf.get_y() + pdf.text_at(pdf.l_margin, pdf.get_y(), pdf.content_w, summary["title"], 22, "B",
                                        ACCENT) + 12)
    top, half = pdf.get_y(), pdf.content_w / 2
    y = top + pdf.text_at(pdf.l_margin, top, half, "BILL TO", 10, "B", ACCENT) + 4
    for line in summary.get("billTo") or []:
        y += pdf.text_at(pdf.l_margin, y, half, line, 11)
    right = top
    for line in [f"{summary['count']} properties", f"Issued: {summary.get('issued', '')}"]:
        right += pdf.text_at(pdf.l_margin + half, right, half, line, 12, align="R")
    pdf.set_y(max(y, right) + 18)
    _items_table(pdf, ("Property", "Price"), summary["rows"])
    pdf.ln(14)
    lines = [(f"Regular price: {money(summary['regular'])}", 9.5, "")] if summary.get("regular") is not None else []
    _total_box(pdf, lines + [(f"{summary['label']}: {money(summary['total'])}", 14, "B")])
    pdf.ln(16)
    pdf.text_at(pdf.l_margin, pdf.get_y(), pdf.content_w,
                "The details for each property are on the pages that follow.", 10)


def build(docs: list[dict], summary: Optional[dict] = None) -> bytes:
    """one estimate, or several approved together: [summary] first, then
    each in full, then each policy once. doc (built by quote_link_service.build_pdf): business{name,address,phone,email},
    logoBase64, kind ('standard'|'fall_cleanup'), title, number, issued, validUntil, status,
    billTo[str], items[{text, amount}], subtotal, discountLabel, discountAmount, total,
    depositText, fallCleanup{cards[{title, hint, options[{name, description, price, selected}]}],
    extras[{name, description, price, checked}], breakdown[[label, amount]], totalText, visitText,
    tables[{title, hint, header, rows[like extras]}] (optional; replaces extras)} (a mowing
    estimate uses the same shape, kind 'mowing'),
    notes, terms, approval{name, date, time, methodText, policyText, recordText, signaturePng},
    policy{title, content} | None"""
    pdf = _Pdf(docs[0].get("business") or {}, docs[0].get("stamp"))
    if summary:
        _summary_page(pdf, summary | {k: docs[0].get(k) for k in ("business", "logoBase64")})
    policies: list[str] = []
    for doc in docs:
        _estimate_pages(pdf, doc)
        policy = doc.get("policy") or {}
        if policy.get("content") and policy["content"] not in policies:
            policies.append(policy["content"])
    for content in policies:
        _policy(pdf, content)
    return bytes(pdf.output())


def _estimate_pages(pdf: _Pdf, doc: dict) -> None:
    pdf.stamp = doc.get("stamp")
    pdf.add_page()
    _letterhead(pdf, doc)
    pdf.ln(18)
    pdf.set_y(pdf.get_y() + pdf.text_at(pdf.l_margin, pdf.get_y(), pdf.content_w,
                                        doc.get("title") or "ESTIMATE", 22, "B", ACCENT) + 12)
    _info_row(pdf, doc)
    pdf.ln(18)
    if doc.get("kind") in {"fall_cleanup", "mowing"}:
        _fall_cleanup_body(pdf, doc)
    else:
        _standard_body(pdf, doc)
    _notes_terms(pdf, doc)
    approval_block(pdf, doc.get("approval") or {})
