import pathlib
from reportlab.lib.pagesizes import A4
from reportlab.lib.units import mm
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen import canvas
from reportlab.platypus import Frame, Paragraph, SimpleDocTemplate, Spacer, Table, TableStyle, PageTemplate
from reportlab.lib.styles import getSampleStyleSheet
from reportlab.lib import colors

OUT = pathlib.Path("/run/media/Harin/Shared/Projects/MoE_Lab/traces/prs/wt-attachments/test/fixtures")
OUT.mkdir(parents=True, exist_ok=True)
styles = getSampleStyleSheet()

def story_pdf(name, flow):
    doc = SimpleDocTemplate(str(OUT / name), pagesize=A4, leftMargin=18*mm, rightMargin=18*mm, topMargin=16*mm, bottomMargin=16*mm)
    doc.build(flow)

# 1 plain
story_pdf("plain.pdf", [
    Paragraph("Plain document opening", styles["Title"]),
    Paragraph("The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs. "
              "This paragraph exists so text extractors have ordinary English prose to find, in order, "
              "across a wrapped line and into a second sentence that ends a thought clearly.", styles["BodyText"]),
    Spacer(1, 6),
    Paragraph("Second paragraph follows here with numbers 0123456789 and punctuation: commas, colons; "
              "semicolons. It stays plain on purpose for the reader comparison.", styles["BodyText"]),
])

# 2 columns (two frames side by side via canvas text)
c = canvas.Canvas(str(OUT / "columns.pdf"), pagesize=A4)
W, H = A4
c.setFont("Helvetica", 12)
left = ["Left column line one", "Left column line two", "Alpha bravo charlie", "Delta echo foxtrot"]
right = ["Right column line one", "Right column line two", "Golf hotel india", "Juliet kilo lima"]
y = H - 60
for i, line in enumerate(left):
    c.drawString(50, y - i * 18, line)
for i, line in enumerate(right):
    c.drawString(W/2 + 30, y - i * 18, line)
c.showPage(); c.save()

# 3 table
data = [["Name", "Score", "Passed"], ["Alice", "91", "Yes"], ["Bo\u0072is", "47", "No"], ["Chen", "88", "Yes"]]
t = Table(data, colWidths=[120, 80, 80])
t.setStyle(TableStyle([("GRID", (0,0), (-1,-1), 0.5, colors.black), ("FONTNAME", (0,0), (-1,0), "Helvetica-Bold")]))
story_pdf("table.pdf", [Paragraph("Results table", styles["Heading1"]), Spacer(1, 8), t,
                       Paragraph("The table above lists three people and their scores.", styles["BodyText"])])

# 4 non-Latin (CID built-in fonts, no font file needed)
from reportlab.pdfbase.cidfonts import UnicodeCIDFont
pdfmetrics.registerFont(UnicodeCIDFont("STSong-Light"))
pdfmetrics.registerFont(UnicodeCIDFont("HeiseiMin-W3"))
from reportlab.lib.styles import ParagraphStyle
cn = ParagraphStyle("cn", parent=styles["BodyText"], fontName="STSong-Light")
ja = ParagraphStyle("ja", parent=styles["BodyText"], fontName="HeiseiMin-W3")
story_pdf("nonlatin.pdf", [
    Paragraph("\u6f22\u5b57\u6d4b\u8bd5\u6587\u672c\u6559\u5b66\u7528\u4f8b\u3002\u8fd9\u662f\u4e2d\u6587\u5185\u5bb9\u3002", cn),
    Spacer(1, 6),
    Paragraph("\u65e5\u672c\u8a9e\u30c6\u30b9\u30c8\u3067\u3059\u3002\u3053\u308c\u306f\u65e5\u672c\u8a9e\u306e\u5185\u5bb9\u3067\u3059\u3002", ja),
])

# 5 + 6 built from plain.pdf via pikepdf below

# 7 scanned (text rendered as an image page)
from PIL import Image, ImageDraw, ImageFont
img = Image.new("RGB", (1240, 1754), "white")
d = ImageDraw.Draw(img)
font = ImageFont.truetype("/usr/share/fonts/liberation-sans-fonts/LiberationSans-Regular.ttf", 44)
lines = ["Scanned page heading", "This text is only pixels.", "No embedded text layer", "exists on this page at all.", "OCR would be needed."]
y = 160
for line in lines:
    d.text((90, y), line, fill="black", font=font)
    y += 80
img_path = "/tmp/opencode/scanned.png"
img.save(img_path)
c = canvas.Canvas(str(OUT / "scanned.pdf"), pagesize=A4)
c.drawImage(img_path, 0, 0, width=A4[0], height=A4[1])
c.showPage(); c.save()

# 8 long multi-page
flow = []
for i in range(1, 21):
    flow.append(Paragraph(f"Page {i} heading marker PAGE{i}START", styles["Heading2"]))
    flow.append(Paragraph(f"Body text for page {i} with some ordinary words to extract in order.", styles["BodyText"]))
story_pdf("long.pdf", flow)

# 9 symbols (DejaVu TTF from the system fonts)
pdfmetrics.registerFont(TTFont("DejaVu", "/usr/share/fonts/liberation-sans-fonts/LiberationSans-Regular.ttf"))
sym = ParagraphStyle("sym", parent=styles["BodyText"], fontName="DejaVu")
story_pdf("symbols.pdf", [
    Paragraph("Prices: \u20ac100, \u00a350, \u00a51000. \u201cSmart quotes\u201d and an em dash \u2014 here.", sym),
    Paragraph("Arrows \u2192 and \u00a9 and \u2122 marks, plus na\u00efve caf\u00e9 words.", sym),
])

# 10 rotated page then a normal page
c = canvas.Canvas(str(OUT / "rotated.pdf"), pagesize=A4)
W, H = A4
c.saveState(); c.translate(W/2, H/2); c.rotate(90); c.setFont("Helvetica", 14)
c.drawString(-180, 0, "ROTATED TEXT LINE READS SIDEWAYS")
c.restoreState(); c.showPage()
c.setFont("Helvetica", 14); c.drawString(60, H-80, "Normal upright second page text.")
c.showPage(); c.save()

# 5 restricted-only + 6 password-locked, from plain.pdf via pikepdf
import pikepdf
src = str(OUT / "plain.pdf")
no_perms = pikepdf.Permissions(accessibility=True, extract=False, modify_annotation=False, modify_assembly=False,
                               modify_form=False, modify_other=False, print_lowres=False, print_highres=False)
restricted = pikepdf.open(src)
restricted.save(str(OUT / "restricted.pdf"), encryption=pikepdf.Encryption(owner="ownerpw", user="", allow=no_perms))
restricted.close()
locked = pikepdf.open(src)
locked.save(str(OUT / "locked.pdf"), encryption=pikepdf.Encryption(owner="ownerpw", user="secret123"))
locked.close()

# Flate-only re-save of plain.pdf: the own reader's home turf (single FlateDecode, no object streams).
plain_doc = pikepdf.open(src)
plain_doc.save(str(OUT / "plain_flate.pdf"), compress_streams=True, object_stream_mode=pikepdf.ObjectStreamMode.disable)
plain_doc.close()

# Locked + scanned: password-protected image-only PDF (no vision model path).
ls = pikepdf.open(str(OUT / "scanned.pdf"))
ls.save(str(OUT / "locked_scanned.pdf"), encryption=pikepdf.Encryption(owner="ownerpw", user="secret123"))
ls.close()

for f in sorted(OUT.glob("*.pdf")):
    print(f.name, f.stat().st_size)
