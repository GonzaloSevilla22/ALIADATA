"""
factura-fiscal-imprimible — grupo 4: la representación impresa de la Factura C.

Tres piezas (D2), cada una con su propio contrato:

  * `build_qr_url` (D4, RG 4892): JSON v1 con los numéricos como NÚMEROS,
    claves en el orden de la especificación, serializado sin espacios, en
    Base64, detrás de `https://www.afip.gob.ar/fe/qr/?p=` (OQ-8). El ejemplo
    oficial de ARCA se reproduce BYTE A BYTE (el literal de abajo es el de la
    especificación "Especificaciones del QR incluido en las facturas
    electrónicas", afip.gob.ar/fe/qr/documentos/QRespecificaciones.pdf,
    verificado contra el PDF en el propose del 2026-09-25).
  * `build_invoice_view` (D2/D6/D8): función PURA que resuelve todos los textos
    desde lo AUTORIZADO (nunca desde la venta actual) y levanta
    `InvoiceNotPrintable` antes que imprimir un dato adivinado.
  * `render_invoice_pdf` (D3/D8): dibuja; se verifica extrayendo el texto con
    `pypdf` (sólo en tests) y espiando `segno.make`.

Caso real: la Factura C 0003-00000501 de Sumar (2026-09-25).
"""
from __future__ import annotations

import base64
import datetime
import io
import json
import pathlib
import re
import uuid
from decimal import Decimal
from unittest.mock import patch

import pytest



def _pypdf():
    """pypdf sólo existe en CI (Backend_Tests.yml), no en requirements.txt. El
    skip vive acá, no a nivel de módulo: si faltara, se saltean SÓLO los tests
    que extraen texto del PDF, nunca los del QR RG 4892 ni los de la vista."""
    return pytest.importorskip("pypdf")

OFFICIAL_EXAMPLE_B64 = (
    "eyJ2ZXIiOjEsImZlY2hhIjoiMjAyMC0xMC0xMyIsImN1aXQiOjMwMDAwMDAwMDA3LCJwdG9WdGEiOjEw"
    "LCJ0aXBvQ21wIjoxLCJucm9DbXAiOjk0LCJpbXBvcnRlIjoxMjEwMCwibW9uZWRhIjoiRE9MIiwiY3R6"
    "Ijo2NSwidGlwb0RvY1JlYyI6ODAsIm5yb0RvY1JlYyI6MjAwMDAwMDAwMDEsInRpcG9Db2RBdXQiOiJF"
    "IiwiY29kQXV0Ijo3MDQxNzA1NDM2NzQ3Nn0="
)

CAE = "71234567890123"

SNAPSHOT = {
    "cuit": "20123456786",
    "razon_social": "PEREZ MARIA LAURA",
    "nombre_fantasia": "Sumar",
    "domicilio_comercial": "Av. San Martín 1234, Mendoza",
    "iva_condition": "monotributista",
    "iibb_condition": None,
    "iibb_numero": "0712345",
    "inicio_actividades": "2019-03-01",
    "ambiente": "produccion",
}

PROFILE = {
    "cuit": "20123456786",
    "razon_social": "PEREZ MARIA LAURA",
    "nombre_fantasia": "Sumar",
    "domicilio_comercial": "Av. San Martín 1234, Mendoza",
    "iva_condition": "monotributista",
    "iibb_condition": None,
    "iibb_numero": "0712345",
    "inicio_actividades": datetime.date(2019, 3, 1),
    "ambiente": "produccion",
}

LINE = {
    "name_snapshot": "Ciclista Lycra con Bolsillos Kaese Talle 2 Negro",
    "quantity": Decimal("1.000"),
    "price": Decimal("32500.00"),
    "subtotal": Decimal("32500.00"),
    "unit_symbol": None,
}


def sumar_doc(**overrides) -> dict:
    base = {
        "id": "caaeccfd-0000-0000-0000-000000000000",
        "account_id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        "status": "authorized",
        "comprobante_type": "factura_c",
        "punto_de_venta": 3,
        "number": 501,
        "total": Decimal("32500.00"),
        "cae": CAE,
        "cae_due_date": datetime.date(2026, 10, 5),
        "fecha_comprobante": datetime.date(2026, 9, 25),
        "receptor_doc_tipo": None,
        "receptor_doc_nro": None,
        "receptor_legal_name": None,
        "receptor_iva_condition": None,
        "client_id": "c1c1c1c1-0000-0000-0000-000000000000",
        "created_at": datetime.datetime(2026, 9, 21, 15, 0, tzinfo=datetime.timezone.utc),
        "emisor_snapshot": dict(SNAPSHOT),
    }
    base.update(overrides)
    return base


def _view(doc=None, profile=PROFILE, lines=(LINE,), kind=None, copy="original"):
    from backend.services.fiscal.invoice_pdf import build_invoice_view

    return build_invoice_view(
        doc if doc is not None else sumar_doc(),
        profile,
        list(lines),
        sale_condition_kind=kind,
        copy=copy,
    )


def _qr_json(url: str) -> tuple[dict, str]:
    from backend.services.fiscal.invoice_pdf import QR_BASE_URL

    assert url.startswith(QR_BASE_URL + "?p=")
    raw = base64.b64decode(url.split("?p=", 1)[1]).decode("utf-8")
    return json.loads(raw), raw


def _pdf_text(pdf_bytes: bytes) -> tuple[str, int]:
    reader = _pypdf().PdfReader(io.BytesIO(pdf_bytes))
    return "\n".join(page.extract_text() or "" for page in reader.pages), len(reader.pages)


# ═══════════════════════════════════════════════════════════════════════════
# 4.2 — QR de ARCA (RG 4892)
# ═══════════════════════════════════════════════════════════════════════════

class TestQR:

    def test_el_ejemplo_oficial_se_reproduce_byte_a_byte(self):
        from backend.services.fiscal.invoice_pdf import QrData, build_qr_url

        url = build_qr_url(QrData(
            fecha=datetime.date(2020, 10, 13),
            cuit=30000000007,
            pto_vta=10,
            tipo_cmp=1,
            nro_cmp=94,
            importe=Decimal("12100"),
            moneda="DOL",
            ctz=Decimal("65"),
            tipo_doc_rec=80,
            nro_doc_rec=20000000001,
            tipo_cod_aut="E",
            cod_aut=70417054367476,
        ))

        assert url == "https://www.afip.gob.ar/fe/qr/?p=" + OFFICIAL_EXAMPLE_B64

    def test_el_qr_de_sumar_codifica_lo_autorizado(self):
        payload, raw = _qr_json(_view().qr_url)

        assert raw == (
            '{"ver":1,"fecha":"2026-09-25","cuit":20123456786,"ptoVta":3,"tipoCmp":11,'
            '"nroCmp":501,"importe":32500,"moneda":"PES","ctz":1,"tipoDocRec":99,'
            f'"nroDocRec":0,"tipoCodAut":"E","codAut":{CAE}}}'
        )
        # numéricos como NÚMEROS, no como texto
        for campo in ("ver", "cuit", "ptoVta", "tipoCmp", "nroCmp", "importe", "ctz",
                      "tipoDocRec", "nroDocRec", "codAut"):
            assert isinstance(payload[campo], int), campo

    def test_importe_con_centavos(self):
        payload, raw = _qr_json(_view(
            sumar_doc(total=Decimal("32500.50")),
            lines=[{**LINE, "price": Decimal("32500.50"), "subtotal": Decimal("32500.50")}],
        ).qr_url)

        assert payload["importe"] == 32500.5
        assert '"importe":32500.5,' in raw

    def test_receptor_identificado_por_cuit(self):
        payload, _ = _qr_json(_view(sumar_doc(
            receptor_doc_tipo=80,
            receptor_doc_nro="30-71234567-8",
            receptor_legal_name="ACME SA",
            receptor_iva_condition="responsable_inscripto",
        )).qr_url)

        assert payload["tipoDocRec"] == 80
        assert payload["nroDocRec"] == 30712345678

    def test_un_doctipo_80_sin_numero_fue_consumidor_final(self):
        """Lo que se mandó a ARCA: el adapter resuelve 80 sin número como 99/0."""
        payload, _ = _qr_json(_view(sumar_doc(receptor_doc_tipo=80, receptor_doc_nro=None)).qr_url)

        assert (payload["tipoDocRec"], payload["nroDocRec"]) == (99, 0)

    def test_dominio_del_ejemplo_oficial(self):
        from backend.services.fiscal.invoice_pdf import QR_BASE_URL

        assert QR_BASE_URL == "https://www.afip.gob.ar/fe/qr/"


# ═══════════════════════════════════════════════════════════════════════════
# 4.4 — Modelo de vista
# ═══════════════════════════════════════════════════════════════════════════

class TestVistaDeSumar:

    def test_textos_de_la_factura(self):
        v = _view()

        assert v.copy_label == "ORIGINAL"
        assert (v.letter, v.code) == ("C", "011")
        assert v.comprobante_number == "0003-00000501"
        assert (v.punto_de_venta, v.numero) == ("0003", "00000501")
        assert v.issue_date == "25/09/2026"
        assert v.issuer_cuit == "20-12345678-6"
        assert v.issuer_iva_legend == "IVA RESPONSABLE MONOTRIBUTO"
        assert v.issuer_iibb == "0712345"
        assert v.issuer_start_date == "01/03/2019"
        assert v.receptor_lines == ("Consumidor Final",)
        assert v.sale_condition == "Contado"
        assert v.total == "$ 32.500,00"
        assert v.cae == CAE
        assert v.cae_due_date == "05/10/2026"
        assert v.filename == "factura-C-0003-00000501.pdf"
        assert v.is_homologacion is False

    def test_la_linea(self):
        (linea,) = _view().lines

        assert linea.description == "Ciclista Lycra con Bolsillos Kaese Talle 2 Negro"
        assert linea.quantity == "1"
        assert linea.unit_price == "$ 32.500,00"
        assert linea.subtotal == "$ 32.500,00"

    def test_cantidad_decimal_con_unidad_y_precio_sub_centavo(self):
        """ventas-unidades-conversion: 450 g a $ 72,22222/g → sin redondeo del
        precio unitario (misma regla que el comprobante interno)."""
        lines = [{
            "name_snapshot": "Queso",
            "quantity": Decimal("450.000"),
            "price": Decimal("72.22222"),
            "subtotal": Decimal("32500.00"),
            "unit_symbol": "g",
        }]
        (linea,) = _view(lines=lines).lines

        assert linea.quantity == "450 g"
        assert linea.unit_price == "$ 72,22222"

    def test_nombre_de_fantasia_grande_y_razon_social_siempre(self):
        """OQ-3: con fantasía, va arriba y la razón social debajo."""
        v = _view()
        assert v.issuer_display_name == "Sumar"
        assert v.issuer_legal_name == "PEREZ MARIA LAURA"

        sin = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "nombre_fantasia": None}),
                    profile={**PROFILE, "nombre_fantasia": None})
        assert sin.issuer_display_name is None
        assert sin.issuer_legal_name == "PEREZ MARIA LAURA"

    def test_el_nombre_del_cliente_no_aparece(self):
        """OQ-5: consumidor final sin identificar → sólo lo declarado a ARCA."""
        v = _view(sumar_doc(receptor_legal_name=None))

        assert v.receptor_lines == ("Consumidor Final",)
        assert all("cliente" not in line.lower() for line in v.receptor_lines)

    def test_duplicado(self):
        assert _view(copy="duplicado").copy_label == "DUPLICADO"

    def test_copia_invalida(self):
        with pytest.raises(ValueError):
            _view(copy="triplicado")


class TestReceptor:

    def test_receptor_cuit_con_razon_social_y_condicion(self):
        v = _view(sumar_doc(
            receptor_doc_tipo=80,
            receptor_doc_nro="30712345678",
            receptor_legal_name="ACME SA",
            receptor_iva_condition="responsable_inscripto",
        ))

        assert v.receptor_lines == (
            "CUIT: 30-71234567-8",
            "ACME SA",
            "Condición frente al IVA: IVA Responsable Inscripto",
        )

    def test_receptor_dni_sin_condicion_es_consumidor_final(self):
        v = _view(sumar_doc(receptor_doc_tipo=96, receptor_doc_nro="12345678"))

        assert v.receptor_lines == (
            "DNI: 12.345.678",
            "Condición frente al IVA: Consumidor Final",
        )


class TestCondicionDeVenta:

    @pytest.mark.parametrize(
        ("kind", "esperada"),
        [("credit", "Cuenta Corriente"), ("cash", "Contado"), ("transfer", "Contado"), (None, "Contado")],
    )
    def test_condicion(self, kind, esperada):
        assert _view(kind=kind).sale_condition == esperada


class TestFotoDelEmisor:

    def test_sin_foto_usa_el_perfil_actual(self):
        """Comprobantes anteriores al change (emisor_snapshot NULL)."""
        v = _view(sumar_doc(emisor_snapshot=None))

        assert v.issuer_legal_name == "PEREZ MARIA LAURA"
        assert v.issuer_address == "Av. San Martín 1234, Mendoza"

    def test_la_foto_gana_sobre_el_perfil(self):
        v = _view(profile={**PROFILE, "domicilio_comercial": "Calle 2, Mendoza"})

        assert v.issuer_address == "Av. San Martín 1234, Mendoza"

    def test_campo_vacio_en_la_foto_se_completa_del_perfil(self):
        v = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "domicilio_comercial": None}),
                  profile={**PROFILE, "domicilio_comercial": "Calle 2, Mendoza"})

        assert v.issuer_address == "Calle 2, Mendoza"

    def test_la_foto_llega_como_texto_json_desde_asyncpg(self):
        v = _view(sumar_doc(emisor_snapshot=json.dumps(SNAPSHOT)))

        assert v.issuer_legal_name == "PEREZ MARIA LAURA"

    def test_iibb_por_condicion(self):
        v = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "iibb_numero": None, "iibb_condition": "Exento"}),
                  profile={**PROFILE, "iibb_numero": None})

        assert v.issuer_iibb == "Exento"

    def test_homologacion(self):
        v = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "ambiente": "homologacion"}))

        assert v.is_homologacion is True


class TestNoSeImprimeConDatosAdivinados:

    def _code(self, **kwargs):
        from backend.services.fiscal.invoice_pdf import InvoiceNotPrintable

        with pytest.raises(InvoiceNotPrintable) as exc_info:
            _view(**kwargs)
        return exc_info.value

    def test_sin_fecha(self):
        exc = self._code(doc=sumar_doc(fecha_comprobante=None))
        assert exc.code == "invoice_date_unknown"
        # No hay un proceso automático que confirme la fecha (el backfill lo corre
        # el administrador): el texto no promete un reintento.
        assert "falta confirmar con ARCA la fecha" in exc.detail
        assert "administrador" in exc.detail
        assert "Estamos confirmando" not in exc.detail

    def test_emisor_incompleto_lista_los_faltantes(self):
        exc = self._code(
            doc=sumar_doc(emisor_snapshot={**SNAPSHOT, "domicilio_comercial": None, "inicio_actividades": None}),
            profile={**PROFILE, "domicilio_comercial": None, "inicio_actividades": None},
        )
        assert exc.code == "issuer_data_incomplete"
        assert exc.missing == ["domicilio_comercial", "inicio_actividades"]

    def test_sin_foto_ni_perfil_falta_todo(self):
        exc = self._code(doc=sumar_doc(emisor_snapshot=None), profile=None)
        assert exc.code == "issuer_data_incomplete"
        assert exc.missing == ["razon_social", "domicilio_comercial", "cuit", "iva_condition",
                               "iibb", "inicio_actividades"]

    def test_iibb_ni_numero_ni_condicion(self):
        exc = self._code(
            doc=sumar_doc(emisor_snapshot={**SNAPSHOT, "iibb_numero": None, "iibb_condition": None}),
            profile={**PROFILE, "iibb_numero": "  ", "iibb_condition": None},
        )
        assert exc.missing == ["iibb"]

    def test_lineas_que_no_suman_el_total(self):
        exc = self._code(lines=[{**LINE, "subtotal": Decimal("30000.00")}])
        assert exc.code == "invoice_lines_mismatch"

    def test_sin_lineas(self):
        exc = self._code(lines=[])
        assert exc.code == "invoice_lines_mismatch"

    def test_un_centavo_de_redondeo_se_tolera(self):
        v = _view(lines=[
            {**LINE, "subtotal": Decimal("16250.00")},
            {**LINE, "subtotal": Decimal("16250.01")},
        ])
        assert v.total == "$ 32.500,00"

    def test_una_nota_de_credito_todavia_no(self):
        exc = self._code(doc=sumar_doc(comprobante_type="nota_credito_b"))
        assert exc.code == "invoice_type_not_printable"

    @pytest.mark.parametrize("status", ["pending_cae", "rejected", "voided"])
    def test_no_autorizado(self, status):
        exc = self._code(doc=sumar_doc(status=status))
        assert exc.code == "fiscal_document_not_authorized"


# ═══════════════════════════════════════════════════════════════════════════
# 4.6 — Render
# ═══════════════════════════════════════════════════════════════════════════

class TestRender:

    def test_es_un_pdf_completo(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        pdf = render_invoice_pdf(_view())

        assert pdf.startswith(b"%PDF")
        assert pdf.rstrip().endswith(b"%%EOF")

    def test_el_texto_tiene_los_datos_obligatorios(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        text, pages = _pdf_text(render_invoice_pdf(_view()))

        assert pages == 1
        for esperado in (
            "ORIGINAL", "FACTURA", "C", "011", "0003", "00000501", "25/09/2026",
            "Sumar", "PEREZ MARIA LAURA", "Av. San Martín 1234, Mendoza", "20-12345678-6",
            "IVA RESPONSABLE MONOTRIBUTO", "0712345", "01/03/2019",
            "Consumidor Final", "Contado",
            "Ciclista Lycra con Bolsillos Kaese Talle 2 Negro", "$ 32.500,00",
            CAE, "05/10/2026", "Comprobante Autorizado",
        ):
            assert esperado in text, esperado
        assert "SIN VALIDEZ FISCAL" not in text

    def test_el_qr_se_construye_con_la_url_exacta(self):
        import segno

        from backend.services.fiscal import invoice_pdf

        view = _view()
        with patch.object(invoice_pdf.segno, "make", wraps=segno.make) as make:
            invoice_pdf.render_invoice_pdf(view)

        make.assert_called_once()
        assert make.call_args.args[0] == view.qr_url

    def test_duplicado(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        text, _ = _pdf_text(render_invoice_pdf(_view(copy="duplicado")))

        assert "DUPLICADO" in text
        assert "ORIGINAL" not in text

    def test_homologacion_lleva_la_marca(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        view = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "ambiente": "homologacion"}))
        text, _ = _pdf_text(render_invoice_pdf(view))

        assert "SIN VALIDEZ FISCAL" in text
        assert "HOMOLOGACION" in text

    def test_muchas_lineas_repiten_el_encabezado(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        lines = [
            {**LINE, "name_snapshot": f"Producto {i:02d}", "price": Decimal("650.00"),
             "subtotal": Decimal("650.00")}
            for i in range(50)
        ]
        text, pages = _pdf_text(render_invoice_pdf(_view(lines=lines)))

        assert pages >= 2
        assert text.count("00000501") >= pages
        assert "Producto 49" in text
        assert "$ 32.500,00" in text
        # el total y el CAE van juntos en la última página
        ultima = _pypdf().PdfReader(io.BytesIO(render_invoice_pdf(_view(lines=lines)))).pages[-1].extract_text()
        assert "Importe Total" in ultima and "Comprobante Autorizado" in ultima

    def test_una_descripcion_larga_no_rompe(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        largo = "Producto con un nombre larguísimo " * 6
        lines = [{**LINE, "name_snapshot": largo}]
        pdf = render_invoice_pdf(_view(lines=lines))

        assert pdf.startswith(b"%PDF")

    def test_el_qr_dibujado_es_modulo_a_modulo_el_de_segno(self):
        """Triangulación del render: el QR se dibuja con rectángulos fusionados
        por corrida; reconstruir la grilla desde el content stream del PDF tiene
        que dar EXACTAMENTE la matriz de segno para la URL (sin decoder de QR
        puro Python, esto prueba el dibujo; el contenido lo prueba el payload)."""
        import re

        import segno

        from backend.services.fiscal import invoice_pdf

        view = _view()
        pdf = invoice_pdf.render_invoice_pdf(view)
        stream = _pypdf().PdfReader(io.BytesIO(pdf)).pages[0].get_contents().get_data().decode("latin-1")

        esperado = [list(row) for row in segno.make(view.qr_url, error="m", micro=False)
                    .matrix_iter(scale=1, border=invoice_pdf._QR_QUIET)]
        n = len(esperado)
        modulo_pt = invoice_pdf._QR_SIZE / n * 72 / 25.4
        x0_pt = invoice_pdf._MARGIN * 72 / 25.4

        rects = [tuple(map(float, m)) for m in
                 re.findall(r"([\d.]+) ([\d.]+) ([\d.]+) ([-\d.]+) re f", stream)]
        qr = [(x, y, w, h) for x, y, w, h in rects
              if abs(abs(h) - modulo_pt) < 0.02 and x0_pt - 0.02 <= x <= x0_pt + 30 * 72 / 25.4]
        assert qr, "no se encontraron los módulos del QR en el PDF"
        top = max(y for _, y, _, _ in qr)

        grilla = [[False] * n for _ in range(n)]
        for x, y, w, _h in qr:
            fila = round((top - y) / modulo_pt)
            desde = round((x - x0_pt) / modulo_pt)
            for col in range(desde, desde + round(w / modulo_pt)):
                grilla[fila + _primera_fila_oscura(esperado)][col] = True

        assert grilla == [[bool(v) for v in row] for row in esperado]


def _primera_fila_oscura(matriz) -> int:
    return next(i for i, row in enumerate(matriz) if any(row))


# ═══════════════════════════════════════════════════════════════════════════
# Los tests del QR NO dependen de pypdf (hallazgo del red team, 2026-09-26)
# ═══════════════════════════════════════════════════════════════════════════

def test_sin_pypdf_los_tests_del_qr_y_de_la_vista_igual_corren(tmp_path):
    """pypdf se instala sólo en CI (Backend_Tests.yml), no en requirements.txt.
    Si faltara, el skip NO puede llevarse puestos los tests del QR RG 4892 (el
    byte a byte contra el ejemplo oficial de ARCA) ni los de la vista pura, que
    no lo usan: sólo se saltean los que extraen texto del PDF. Se corre este
    mismo archivo en un proceso aparte con un `pypdf` que no importa."""
    import os
    import pathlib
    import subprocess
    import sys

    (tmp_path / "pypdf.py").write_text('raise ImportError("pypdf bloqueado por el test")\n', encoding="utf-8")
    repo_root = pathlib.Path(__file__).resolve().parents[2]
    env = {k: v for k, v in os.environ.items() if not k.startswith("COV_CORE")}
    env["PYTHONPATH"] = os.pathsep.join(filter(None, [str(tmp_path), env.get("PYTHONPATH")]))
    selected = [f"{pathlib.Path(__file__).resolve()}::{cls}"
                for cls in ("TestQR", "TestVistaDeSumar", "TestReceptor", "TestCondicionDeVenta",
                            "TestFotoDelEmisor", "TestNoSeImprimeConDatosAdivinados")]

    result = subprocess.run(
        [sys.executable, "-m", "pytest", *selected, "-q", "-rs", "-p", "no:cacheprovider"],
        cwd=repo_root, env=env, capture_output=True, text=True, timeout=180,
    )

    out = result.stdout + result.stderr
    assert result.returncode == 0, out
    assert " passed" in out, out
    assert "skipped" not in out, out


# ═══════════════════════════════════════════════════════════════════════════
# documentos-marca-empresa (tanda B, grupo 13) — la Factura C suma LOGO, CONTACTO
# y COLOR de la marca de la cuenta sin tocar nada fiscal (design D11).
#
# Strict TDD: escritos antes de `render_invoice_pdf(view, branding)`, del recuadro
# del emisor medido (`layout_invoice_header`) y de la marca en
# `invoice_print_service`. Supera OQ-1 y OQ-4 de `factura-fiscal-imprimible` (la
# factura no imprimía teléfono, email ni web): por pedido del PO del 2026-10-11
# ("toda la información de la empresa y el logo" en todos los papeles).
# ═══════════════════════════════════════════════════════════════════════════

_GOLDEN_LAYOUT = json.loads(
    (pathlib.Path(__file__).parent / "fixtures" / "invoice_pdf_sin_marca_layout.json").read_text(encoding="utf-8")
)

_RPC_EMPTY = {
    "nombre_fantasia": None, "razon_social": None, "cuit": None, "domicilio_comercial": None,
    "business_name": None, "phone": None, "iva_condition": None,
    "brand_display_name": None, "brand_legal_name": None, "brand_tax_id": None, "brand_address": None,
    "brand_phone": None, "brand_email": None, "brand_website": None, "brand_footer_note": None,
    "palette_preset": None, "accent_color": None, "logo_sha256": None,
}

BLUE = (29, 78, 216)        # #1d4ed8, el preset "azul"
INK = (30, 41, 59)
MUTED = (100, 116, 139)
SURFACE = (241, 245, 249)
WHITE = (255, 255, 255)
BLACK = (0, 0, 0)
PT = 72 / 25.4              # puntos por milímetro
ACCOUNT = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
HEAD_LABELS = ("Descripci\xf3n", "Cantidad", "Precio unitario", "Subtotal")


def _brand(*, preset=None, accent=None, logo=None, **rpc_over):
    """La marca armada con la cascada REAL a partir de lo que devolvería la RPC."""
    from backend.services.commercial_documents.branding import branding_from_rpc

    raw = dict(_RPC_EMPTY, palette_preset=preset, accent_color=accent)
    raw.update(rpc_over)
    return branding_from_rpc(raw, logo)


def _logo(size=(400, 100)):
    from PIL import Image

    from backend.services.commercial_documents.logo import normalize_logo

    buf = io.BytesIO()
    Image.new("RGBA", size, (200, 30, 30, 255)).save(buf, "PNG")
    return normalize_logo(buf.getvalue())


FULL_CONTACT = dict(brand_phone="2615550101", brand_email="ventas@negocio.com.ar", brand_website="negocio.com.ar")


def _render(view, branding=None) -> bytes:
    from backend.services.fiscal.invoice_pdf import render_invoice_pdf

    return render_invoice_pdf(view) if branding is None else render_invoice_pdf(view, branding)


def _layout(pdf: bytes) -> list[list[list]]:
    """Por página, [texto, x, y, cuerpo] de cada texto dibujado, tal como lo ve un lector."""
    pages = []
    for page in _pypdf().PdfReader(io.BytesIO(pdf)).pages:
        items: list[list] = []

        def visit(text, cm, tm, font, size, items=items):
            if text.strip():
                items.append([text, round(tm[4], 2), round(tm[5], 2), round(size, 2)])

        page.extract_text(visitor_text=visit)
        pages.append(items)
    return pages


def _same_layout(actual, expected) -> bool:
    if len(actual) != len(expected):
        return False
    for page_a, page_e in zip(actual, expected):
        if len(page_a) != len(page_e):
            return False
        for (ta, xa, ya, sa), (te, xe, ye, se) in zip(page_a, page_e):
            if ta != te or abs(xa - xe) > 0.06 or abs(ya - ye) > 0.06 or abs(sa - se) > 0.01:
                return False
    return True


_STREAM_TOKEN = re.compile(
    r"(?P<rgb>[\d.]+ [\d.]+ [\d.]+) rg\b"
    r"|(?P<gray>[\d.]+) g\b"
    r"|\((?P<text>(?:\\.|[^\\)])*)\) Tj"
    r"|(?P<rect>-?[\d.]+ -?[\d.]+ -?[\d.]+ -?[\d.]+) re (?P<paint>[fBS])"
    r"|(?P<iw>[\d.]+) 0 0 (?P<ih>[\d.]+) (?P<ix>[\d.]+) (?P<iy>[\d.]+) cm /I\d+ Do"
    r"|(?<![\w.])(?P<push>q)(?![\w.])"
    r"|(?<![\w.])(?P<pop>Q)(?![\w.])"
)


def _rgb(triplet: str) -> tuple[int, int, int]:
    return tuple(round(float(v) * 255) for v in triplet.split())  # type: ignore[return-value]


def _events(pdf: bytes) -> list[list[tuple]]:
    """Por página, los eventos de dibujo con el color de RELLENO vigente (el de los textos y el
    de los rectángulos): `("text", str, rgb)`, `("rect", (x, y, w, h), paint, rgb)` y
    `("image", (w, h, x, y))` (esquina inferior izquierda, en puntos). Respeta `q`/`Q`: fpdf2
    escribe el color de cada texto dentro de su propio grupo gráfico y, al cerrarlo, el color
    vuelve al anterior."""
    pages = []
    for page in _pypdf().PdfReader(io.BytesIO(pdf)).pages:
        stream = page.get_contents().get_data().decode("latin-1")
        fill, stack, events = BLACK, [], []
        for m in _STREAM_TOKEN.finditer(stream):
            if m.group("rgb"):
                fill = _rgb(m.group("rgb"))
            elif m.group("gray"):
                level = round(float(m.group("gray")) * 255)
                fill = (level, level, level)
            elif m.group("push"):
                stack.append(fill)
            elif m.group("pop"):
                fill = stack.pop() if stack else fill
            elif m.group("text") is not None:
                events.append(("text", m.group("text"), fill))
            elif m.group("rect"):
                events.append(("rect", tuple(float(v) for v in m.group("rect").split()), m.group("paint"), fill))
            elif m.group("iw"):
                events.append(("image", tuple(float(m.group(k)) for k in ("iw", "ih", "ix", "iy"))))
        pages.append(events)
    return pages


def _images(pdf: bytes) -> int:
    return sum(len(page.images) for page in _pypdf().PdfReader(io.BytesIO(pdf)).pages)


def _header_box(events) -> tuple[float, float]:
    """(arriba, abajo) en puntos del recuadro del encabezado: el rectángulo de 186 mm de ancho
    más alto de la página (el del receptor es más bajo)."""
    boxes = [e[1] for e in events if e[0] == "rect" and e[2] == "S" and abs(e[1][2] - 186 * PT) < 0.05]
    top, _x, height = max(((b[1], b[0], abs(b[3])) for b in boxes), key=lambda t: t[2])
    return top, top - height


@pytest.fixture(autouse=True)
def _fresh_logo_cache():
    from backend.services.commercial_documents.branding import clear_logo_cache

    clear_logo_cache()
    yield
    clear_logo_cache()


def _lines(count: int) -> list[dict]:
    return [{**LINE, "name_snapshot": f"Producto {i:02d}", "price": Decimal("650.00"),
             "subtotal": Decimal("650.00")} for i in range(count)]


def _golden_views():
    return {
        "sumar_1_linea": _view(),
        "sumar_homologacion_duplicado": _view(
            sumar_doc(emisor_snapshot={**SNAPSHOT, "ambiente": "homologacion"}), copy="duplicado"),
        "sumar_sin_fantasia_55_lineas": _view(
            sumar_doc(emisor_snapshot={**SNAPSHOT, "nombre_fantasia": None}, total=Decimal("35750.00")),
            lines=_lines(55)),
    }


class TestSinMarcaLaFacturaQuedaComoHoy:
    """Sin marca configurada (o con la marca por defecto) la factura es la de antes de este cambio:
    mismo texto, mismas posiciones, sin imágenes. El dibujo anterior se congeló en
    `fixtures/invoice_pdf_sin_marca_layout.json` desde el render previo al cambio."""

    @pytest.mark.parametrize("name", list(_GOLDEN_LAYOUT))
    def test_el_render_sin_marca_conserva_texto_y_posiciones(self, name):
        assert _same_layout(_layout(_render(_golden_views()[name])), _GOLDEN_LAYOUT[name])

    @pytest.mark.parametrize("name", list(_GOLDEN_LAYOUT))
    def test_una_cuenta_sin_marca_recibe_la_misma_factura(self, name):
        """La marca que resuelve `resolve_document_branding` para una cuenta que nunca la configuró
        (Neutro, sin logo, sin contacto) NO cambia nada, ni siquiera con el teléfono del dueño."""
        branding = _brand(business_name="Almacén Don José", phone="2615550101")
        pdf = _render(_golden_views()[name], branding)

        assert _same_layout(_layout(pdf), _GOLDEN_LAYOUT[name])
        assert _images(pdf) == 0

    def test_el_telefono_del_duenio_no_se_imprime_en_la_factura(self):
        text, _ = _pdf_text(_render(_view(), _brand(business_name="Almacén Don José", phone="2615550101")))

        assert "2615550101" not in text
        assert "Tel:" not in text


class TestConLaMarcaDeLaCuenta:

    def test_logo_y_las_tres_lineas_de_contacto(self):
        pdf = _render(_view(), _brand(logo=_logo(), **FULL_CONTACT))
        text, pages = _pdf_text(pdf)

        assert pages == 1 and _images(pdf) == 1
        for esperado in ("2615550101", "ventas@negocio.com.ar", "negocio.com.ar"):
            assert esperado in text, esperado

    def test_todo_el_contenido_de_la_factura_sin_marca_sigue_estando(self):
        """La marca SUMA (logo y contacto): ningún texto de la factura sin marca desaparece."""
        sin_marca = [item[0] for item in _GOLDEN_LAYOUT["sumar_1_linea"][0]]
        con_marca = {item[0] for item in _layout(_render(_view(), _brand(logo=_logo(), **FULL_CONTACT)))[0]}

        assert set(sin_marca) <= con_marca

    def test_las_lineas_de_contacto_van_debajo_de_la_leyenda_de_iva_en_su_orden(self):
        y_of = {text: y for text, _x, y, _s in _layout(_render(_view(), _brand(**FULL_CONTACT)))[0]}

        assert y_of["IVA RESPONSABLE MONOTRIBUTO"] > y_of["Tel: 2615550101"] > y_of["ventas@negocio.com.ar"] \
            > y_of["negocio.com.ar"]

    def test_solo_email_no_inventa_telefono_ni_web(self):
        items = [t for t, *_ in _layout(_render(_view(), _brand(brand_email="ventas@negocio.com.ar")))[0]]

        assert "ventas@negocio.com.ar" in items
        assert not any(t.startswith("Tel:") or t == "negocio.com.ar" for t in items)

    def test_el_contacto_nuevo_pasa_por_el_sanitizador_cp1252(self):
        """El guion largo de un texto NUEVO se imprime (los textos fiscales existentes conservan `_latin1`)."""
        text, _ = _pdf_text(_render(_view(), _brand(brand_website="negocio.com.ar — Mendoza")))

        assert "negocio.com.ar — Mendoza" in text

    def test_la_leyenda_al_pie_de_la_marca_no_va_en_la_factura(self):
        pdf = _render(_view(), _brand(brand_footer_note="Precios con IVA incluido. Alias: comercio.ejemplo", **FULL_CONTACT))
        text, _ = _pdf_text(pdf)

        assert "Precios con IVA incluido" not in text and "comercio.ejemplo" not in text

    def test_una_marca_con_otra_identidad_no_cambia_lo_fiscal_impreso(self):
        """Los datos fiscales salen de la foto congelada, nunca de la marca (design D11)."""
        view = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "razon_social": "Ejemplo Textil SRL",
                                                "nombre_fantasia": None}),
                     profile={**PROFILE, "razon_social": "Ejemplo Textil SRL", "nombre_fantasia": None})
        branding = _brand(brand_display_name="Sumar", brand_legal_name="Otra SA", brand_tax_id="20111111112",
                          brand_address="Otro domicilio 999", **FULL_CONTACT)
        text, _ = _pdf_text(_render(view, branding))

        assert "Ejemplo Textil SRL" in text
        for ajeno in ("Otra SA", "Otro domicilio 999", "20-11111111-2", "20111111112"):
            assert ajeno not in text, ajeno
        assert "20-12345678-6" in text                        # el CUIT de la foto

    def test_la_vista_fiscal_no_conoce_la_marca(self):
        """`build_invoice_view` no cambia: la marca entra sólo al render y no a la foto del emisor."""
        import dataclasses

        from backend.services.fiscal.invoice_pdf import InvoiceView

        campos = {f.name for f in dataclasses.fields(InvoiceView)}
        assert not {name for name in campos if "brand" in name or "logo" in name or "palette" in name}


class TestPaletaSoloEnLoNoFiscal:

    def _events(self, preset=None, accent=None, **kwargs):
        return _events(_render(_view(**kwargs), _brand(preset=preset, accent=accent) if preset else None))

    def test_el_titulo_y_la_banda_de_la_tabla_usan_el_azul(self):
        events = self._events("azul")[0]

        titulo = [e for e in events if e[0] == "text" and e[1] == "FACTURA"]
        banda = [e for e in events if e[0] == "rect" and e[2] == "f" and e[3] == BLUE]
        assert [t[2] for t in titulo] == [BLUE]
        # UN solo relleno de punta a punta (186 × 7 mm): cuatro celdas rellenas por separado dejan una línea
        # clara en cada unión al verlas en pantalla.
        assert len(banda) == 1
        assert round(banda[0][1][2] / PT, 2) == 186.0 and round(abs(banda[0][1][3]) / PT, 2) == 7.0

    def test_el_texto_de_la_banda_es_el_de_mayor_contraste(self):
        rotulos = [(e[1], e[2]) for e in self._events("azul")[0] if e[0] == "text" and e[1] in HEAD_LABELS]

        assert sorted(rotulos) == sorted((label, WHITE) for label in HEAD_LABELS)

    def test_el_azul_aparece_solo_en_el_titulo_y_en_la_banda(self):
        azul = [e for e in self._events("azul")[0] if e[0] != "image" and e[-1] == BLUE]

        assert sorted((e[0], e[1] if e[0] == "text" else e[2]) for e in azul) \
            == sorted([("text", "FACTURA"), ("rect", "f")])

    @pytest.mark.parametrize("preset", ["azul", "bordo", "verde", "grafito"])
    def test_lo_fiscal_no_cambia_de_color_con_ninguna_paleta(self, preset):
        """Todo texto que no sea el título ni los rótulos de la banda se dibuja con el MISMO color que
        sin paleta: ni el recuadro de la letra, ni el CAE, ni el receptor, ni los totales se tiñen."""
        def colores(events):
            return [(e[1], e[2]) for e in events[0] if e[0] == "text" and e[1] != "FACTURA" and e[1] not in HEAD_LABELS]

        sin_paleta = colores(self._events())
        con_paleta = colores(self._events(preset))

        assert con_paleta == sin_paleta
        assert {c for _t, c in con_paleta} <= {INK, MUTED, BLACK}

    def test_con_neutro_el_titulo_y_la_banda_quedan_como_hoy(self):
        events = self._events()[0]

        assert [e[2] for e in events if e[0] == "text" and e[1] == "FACTURA"] == [INK]
        assert [e[2] for e in events if e[0] == "text" and e[1] in HEAD_LABELS] == [INK] * 4
        assert len([e for e in events if e[0] == "rect" and e[2] == "f" and e[3] == SURFACE]) == 1

    def test_con_neutro_no_hay_ningun_color_de_acento(self):
        usados = {e[-1] for page in self._events() for e in page if e[0] != "image"}

        assert usados <= {INK, MUTED, SURFACE, WHITE, BLACK}

    def test_el_qr_se_dibuja_siempre_negro_sobre_blanco(self):
        import segno

        from backend.services.fiscal import invoice_pdf

        view = _view()
        pdf = _render(view, _brand(preset="azul"))
        rows = list(segno.make(view.qr_url, error="m", micro=False).matrix_iter(scale=1, border=invoice_pdf._QR_QUIET))
        module_pt = invoice_pdf._QR_SIZE / len(rows) * PT
        rects = [e for e in _events(pdf)[0] if e[0] == "rect" and e[2] == "f"]
        qr = [e for e in rects if abs(abs(e[1][3]) - module_pt) < 0.02]

        assert qr and {e[3] for e in qr} == {BLACK}
        # nada coloreado se superpone al cuadrado del QR (los módulos son los únicos rellenos ahí)
        x0 = min(e[1][0] for e in qr)
        x1 = max(e[1][0] + e[1][2] for e in qr)
        y_top = max(e[1][1] for e in qr)
        y_bottom = min(e[1][1] + e[1][3] for e in qr)
        for e in rects:
            if e in qr:
                continue
            x, y, w, h = e[1]
            solapa = not (x + w <= x0 or x >= x1 or max(y, y + h) <= y_bottom or min(y, y + h) >= y_top)
            assert not solapa, e

    def test_la_banda_de_la_tabla_se_repite_con_la_paleta_en_cada_pagina(self):
        paginas = self._events("azul", lines=_lines(50))

        assert len(paginas) >= 2
        for events in paginas:
            assert len([e for e in events if e[0] == "rect" and e[2] == "f" and e[3] == BLUE]) == 1
            assert [e[2] for e in events if e[0] == "text" and e[1] == "FACTURA"] == [BLUE]
        # el cuerpo de la tabla NO hereda el color del texto de la banda (blanco sobre blanco)
        cuerpo = [e for events in paginas for e in events if e[0] == "text" and e[1].startswith("Producto")]
        assert cuerpo and {e[2] for e in cuerpo} == {INK}
        # los totales y el CAE de la última página, tampoco
        ultima = {e[1]: e[2] for e in paginas[-1] if e[0] == "text"}
        assert ultima["Importe Total:"] == INK and ultima["Comprobante Autorizado"] == INK


def _geometry_pdf(view, branding):
    from backend.services.fiscal import invoice_pdf

    pdf = invoice_pdf._InvoicePDF(view, branding)
    pdf.add_page()
    return pdf, invoice_pdf.layout_invoice_header(pdf, view, branding)


_FANTASIA_LARGA = "Comercio de Ejemplo y Accesorios para Toda la Familia"


class TestElRecuadroDelEmisorSeMideAntesDeDibujar:

    def test_sin_logo_ni_contacto_el_recuadro_mide_lo_de_siempre(self):
        _pdf, layout = _geometry_pdf(_view(), None)

        assert layout.box_height == pytest.approx(42.0)
        assert layout.box_top == pytest.approx(19.0)

    def test_crece_con_logo_cuadrado_fantasia_larga_y_tres_lineas_de_contacto(self):
        view = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "nombre_fantasia": _FANTASIA_LARGA}))
        branding = _brand(logo=_logo((1000, 1000)), **FULL_CONTACT)
        pdf, layout = _geometry_pdf(view, branding)
        left = layout.left

        lx, ly, lw, lh = left.logo_rect
        assert (lw, lh) == (pytest.approx(16.0), pytest.approx(16.0))      # cuadrado: el alto limita
        assert layout.box_height > 42.0 + 10.0
        assert ly >= layout.box_top and lx >= 12.0                          # el logo arranca dentro del recuadro
        assert left.name_y >= ly + lh                                       # el nombre empieza DEBAJO del logo
        assert len(left.items[0].lines) >= 2                                # la fantasía larga se parte en renglones
        assert left.y + left.height <= layout.box_bottom - 3.0 + 1e-6       # todo adentro, con su margen
        assert pdf.get_y() == pytest.approx(layout.box_bottom + 3.0)        # la tabla arranca debajo del recuadro

    def test_logo_horizontal_4_a_1_entra_en_40_mm_de_ancho(self):
        _pdf, layout = _geometry_pdf(_view(), _brand(logo=_logo((1000, 250))))

        _x, _y, w, h = layout.left.logo_rect
        assert (w, h) == (pytest.approx(40.0), pytest.approx(10.0))

    def test_sin_nombre_de_fantasia_el_nombre_es_la_razon_social_en_13_pt(self):
        view = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "nombre_fantasia": None}),
                     profile={**PROFILE, "nombre_fantasia": None})
        _pdf, layout = _geometry_pdf(view, _brand(logo=_logo(), brand_email="ventas@negocio.com.ar"))
        item_texts = [" ".join(item.lines) for item in layout.left.items]

        assert item_texts[0] == "PEREZ MARIA LAURA"
        assert item_texts.count("PEREZ MARIA LAURA") == 1
        assert layout.left.items[0].size == 13.0
        assert "ventas@negocio.com.ar" in item_texts

    def test_el_recuadro_dibujado_contiene_logo_nombre_iva_y_contacto(self):
        """Verificación independiente del helper: se lee del PDF final."""
        view = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "nombre_fantasia": _FANTASIA_LARGA}))
        pdf = _render(view, _brand(logo=_logo((1000, 1000)), **FULL_CONTACT))
        events = _events(pdf)[0]
        top, bottom = _header_box(events)

        assert top - bottom > (42.0 + 10) * PT                                  # creció
        w, h, _ix, iy = next(e[1] for e in events if e[0] == "image")
        assert bottom < iy and iy + h < top                                     # el logo está adentro
        textos = {t[0]: t for t in _layout(pdf)[0]}
        for clave in ("IVA RESPONSABLE MONOTRIBUTO", "Tel: 2615550101", "ventas@negocio.com.ar", "negocio.com.ar"):
            assert bottom + 2.0 <= textos[clave][2] <= top, clave
        banda_top = next(e[1][1] for e in events if e[0] == "rect" and e[2] == "f")
        assert banda_top < bottom                                               # la tabla arranca debajo

    def test_con_muchas_lineas_cada_pagina_repite_el_encabezado_con_el_logo(self):
        view = _view(sumar_doc(emisor_snapshot={**SNAPSHOT, "nombre_fantasia": _FANTASIA_LARGA},
                               total=Decimal("39000.00")), lines=_lines(60))
        branding = _brand(logo=_logo((1000, 1000)), **FULL_CONTACT)
        pdf = _render(view, branding)
        paginas, diseno = _events(pdf), _layout(pdf)

        assert len(paginas) >= 3
        for events, items in zip(paginas, diseno):
            imagenes = [e[1] for e in events if e[0] == "image"]
            assert len(imagenes) == 1                                           # el logo, en CADA página
            top, bottom = _header_box(events)
            w, h, _ix, iy = imagenes[0]
            assert bottom < iy and iy + h < top
            textos = {t[0]: t[2] for t in items}
            assert bottom < textos["negocio.com.ar"] < top
            assert bottom < textos["IVA RESPONSABLE MONOTRIBUTO"] < top
            assert max(e[1][1] for e in events if e[0] == "rect" and e[2] == "f") < bottom   # la tabla, debajo
        # el logo se incrusta UNA sola vez aunque se dibuje en cada página
        una_pagina = _render(_view(), branding)
        assert pdf.count(b"/Subtype /Image") == una_pagina.count(b"/Subtype /Image") > 0
        text, pages = _pdf_text(pdf)
        assert "Producto 59" in text and text.count("00000501") >= pages


class TestLaMarcaSeResuelveDeLaCuentaDelComprobante:

    @staticmethod
    def _repos(raw=None, *, error=None):
        from unittest.mock import AsyncMock

        doc_repo = AsyncMock()
        doc_repo.get_by_id.return_value = sumar_doc()
        doc_repo.get_invoice_lines.return_value = {"lines": [LINE], "sale_condition_kind": None}
        profile_repo = AsyncMock()
        profile_repo.get_by_account_id.return_value = PROFILE
        branding_repo = AsyncMock()
        if error is not None:
            branding_repo.get_commercial_issuer.side_effect = error
        else:
            branding_repo.get_commercial_issuer.return_value = raw
        branding_repo.get_document_logo.return_value = None
        return doc_repo, profile_repo, branding_repo

    async def test_pide_la_marca_de_la_cuenta_del_comprobante_y_la_imprime(self):
        from backend.services.fiscal.invoice_print_service import get_invoice_pdf

        raw = dict(_RPC_EMPTY, palette_preset="azul", **FULL_CONTACT)
        doc_repo, profile_repo, branding_repo = self._repos(raw)

        pdf, filename = await get_invoice_pdf(doc_repo, profile_repo, branding_repo, account_id=ACCOUNT,
                                              doc_id=uuid.UUID(sumar_doc()["id"]))

        branding_repo.get_commercial_issuer.assert_awaited_once_with(ACCOUNT)
        text, _ = _pdf_text(pdf)
        assert "ventas@negocio.com.ar" in text and filename == "factura-C-0003-00000501.pdf"
        assert any(e[0] == "rect" and e[3] == BLUE for e in _events(pdf)[0])

    async def test_baja_los_bytes_del_logo_solo_si_la_marca_tiene_huella(self):
        from backend.services.fiscal.invoice_print_service import get_invoice_pdf

        logo = _logo()
        doc_repo, profile_repo, branding_repo = self._repos(dict(_RPC_EMPTY, logo_sha256=logo.sha256))
        branding_repo.get_document_logo.return_value = {"logo_image": logo.data, "logo_mime": logo.mime,
                                                        "logo_sha256": logo.sha256}

        pdf, _ = await get_invoice_pdf(doc_repo, profile_repo, branding_repo, account_id=ACCOUNT,
                                       doc_id=uuid.UUID(sumar_doc()["id"]))

        assert _images(pdf) == 1
        branding_repo.get_document_logo.assert_awaited_once_with(ACCOUNT)

    async def test_una_cuenta_sin_huella_no_baja_ningun_logo(self):
        from backend.services.fiscal.invoice_print_service import get_invoice_pdf

        doc_repo, profile_repo, branding_repo = self._repos(dict(_RPC_EMPTY))

        pdf, _ = await get_invoice_pdf(doc_repo, profile_repo, branding_repo, account_id=ACCOUNT,
                                       doc_id=uuid.UUID(sumar_doc()["id"]))

        branding_repo.get_document_logo.assert_not_awaited()
        assert _images(pdf) == 0

    async def test_si_la_marca_no_se_puede_leer_la_factura_sale_igual_sin_marca(self, caplog):
        """Reimprimir una factura autorizada no puede quedar bloqueado por un detalle de presentación."""
        import logging

        from backend.services.fiscal.invoice_print_service import get_invoice_pdf

        doc_repo, profile_repo, branding_repo = self._repos(error=RuntimeError("la base no contesta"))
        with caplog.at_level(logging.WARNING):
            pdf, _ = await get_invoice_pdf(doc_repo, profile_repo, branding_repo, account_id=ACCOUNT,
                                           doc_id=uuid.UUID(sumar_doc()["id"]))

        assert _same_layout(_layout(pdf), _GOLDEN_LAYOUT["sumar_1_linea"])
        assert any("marca" in r.getMessage().lower() and r.levelno >= logging.WARNING for r in caplog.records)

    async def test_un_error_de_la_factura_no_se_traga_con_la_marca(self):
        """La degradación es SÓLO de la marca: un comprobante inexistente sigue siendo 404."""
        from backend.core.errors import ProblemHTTPException
        from backend.services.fiscal.invoice_print_service import get_invoice_pdf

        doc_repo, profile_repo, branding_repo = self._repos({})
        doc_repo.get_by_id.return_value = None
        with pytest.raises(ProblemHTTPException) as exc:
            await get_invoice_pdf(doc_repo, profile_repo, branding_repo, account_id=ACCOUNT,
                                       doc_id=uuid.UUID(sumar_doc()["id"]))

        assert exc.value.status_code == 404
        branding_repo.get_commercial_issuer.assert_not_awaited()


# ══════════════════════════════════════════════════════════════════════════════
# Código del producto en el detalle de la factura (fix codigo-en-comprobantes)
#
# Variantes que se llaman igual que su padre ("MARCO PF/ABRIR" 2216-03 / 2216-05)
# salían indistinguibles. El código acompaña a la descripción; no toca ningún
# dato fiscal (importes, CAE, QR).
# ══════════════════════════════════════════════════════════════════════════════

class TestCodigoDelProductoEnElDetalle:
    def test_la_linea_lleva_el_codigo_y_conserva_la_descripcion(self):
        view = _view(lines=({**LINE, "name_snapshot": "MARCO PF/ABRIR", "sku_snapshot": " 2216-05 "},))

        assert view.lines[0].code == "2216-05"
        assert view.lines[0].description == "MARCO PF/ABRIR"

    @pytest.mark.parametrize("extra", [{}, {"sku_snapshot": None}, {"sku_snapshot": "  "}])
    def test_sin_codigo_la_linea_no_lleva_ninguno(self, extra):
        assert _view(lines=({**LINE, **extra},)).lines[0].code is None

    def test_el_pdf_tiene_una_columna_de_codigo_delante_de_la_descripcion(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        # el detalle tiene que sumar lo autorizado (32.500): 10.000 + 12.500 + 10.000
        def linea(nombre, importe, **extra):
            return {**LINE, "name_snapshot": nombre, "quantity": Decimal("1"),
                    "price": Decimal(importe), "subtotal": Decimal(importe), **extra}

        lines = (
            linea("MARCO PF/ABRIR", "10000.00", sku_snapshot="2216-03"),
            linea("CONTRAVIDRIO CURVO", "12500.00", sku_snapshot="2230-05"),
            linea("Flete", "10000.00"),
        )
        text, _ = _pdf_text(render_invoice_pdf(_view(lines=lines)))

        assert text.index("Código") < text.index("Descripción")
        assert text.index("2216-03") < text.index("MARCO PF/ABRIR") < text.index("2230-05")
        assert text.index("2230-05") < text.index("CONTRAVIDRIO CURVO") < text.index("Flete")
        assert "Cód." not in text

    def test_sin_codigos_el_pdf_no_tiene_la_columna(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        text, _ = _pdf_text(render_invoice_pdf(_view()))
        assert "Código" not in text and "Cód." not in text

    def test_muchas_lineas_con_codigo_repiten_la_columna_en_cada_pagina(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        lines = [
            {**LINE, "name_snapshot": f"Perfil {i:02d}", "sku_snapshot": f"P-{i:02d}",
             "quantity": Decimal("1"), "price": Decimal("650.00"), "subtotal": Decimal("650.00")}
            for i in range(50)
        ]
        pdf = render_invoice_pdf(_view(lines=lines))
        paginas = [p.extract_text() for p in _pypdf().PdfReader(io.BytesIO(pdf)).pages]

        assert len(paginas) >= 2
        assert all("Código" in pagina for pagina in paginas)
        assert all(f"P-{i:02d}" in "\n".join(paginas) for i in range(50))

    def test_un_codigo_largo_no_rompe(self):
        from backend.services.fiscal.invoice_pdf import render_invoice_pdf

        lines = ({**LINE, "sku_snapshot": "ABCDEFGHIJ-0123456789-KLMNOPQRST"},)
        text, _ = _pdf_text(render_invoice_pdf(_view(lines=lines)))

        assert "$ 32.500,00" in text


# ═══════════════════════════════════════════════════════════════════════════
# factura-a-b-responsable-inscripto (grupo 7, design D10) — Factura A y B.
#
# Strict TDD: escritos antes de sumar A y B a `PRINTABLE_TYPES`. Todos los
# datos son inventados. Los golden de Factura C de arriba NO se tocan.
# ═══════════════════════════════════════════════════════════════════════════

RI_SNAPSHOT = {**SNAPSHOT, "iva_condition": "responsable_inscripto", "nombre_fantasia": "Sumar"}

LEYENDA_A_MONOTRIBUTO = (
    "El crédito fiscal discriminado en el presente comprobante, sólo podrá ser computado a "
    "efectos del Régimen de Sostenimiento e Inclusión Fiscal para Pequeños Contribuyentes de "
    "la Ley Nº 27.618"
)


def _item(item_id: str, name: str, quantity: str, price: str, subtotal: str, **extra) -> dict:
    return {
        "item_id": item_id, "name_snapshot": name, "quantity": Decimal(quantity),
        "price": Decimal(price), "subtotal": Decimal(subtotal), "unit_symbol": None, **extra,
    }


# Design D5: 999,99 al 21 % + 333,33 al 10,5 %.
DOS_LINEAS = (
    _item("11111111-0000-0000-0000-000000000001", "Campera de abrigo", "3.000", "333.33", "999.99"),
    _item("11111111-0000-0000-0000-000000000002", "Libro de cocina", "1.000", "333.33", "333.33"),
)
DOS_ALICUOTAS = {
    "alicuotas": [
        {"id": 5, "rate": "21", "base": "826.44", "amount": "173.55"},
        {"id": 4, "rate": "10.5", "base": "301.66", "amount": "31.67"},
    ],
    "lineas": [
        {"item_id": DOS_LINEAS[0]["item_id"], "rate": "21", "net": "826.44", "iva": "173.55"},
        {"item_id": DOS_LINEAS[1]["item_id"], "rate": "10.5", "net": "301.66", "iva": "31.67"},
    ],
}

UNA_LINEA_100 = (_item("11111111-0000-0000-0000-000000000003", "Cuaderno", "1.000", "100.00", "100.00"),)
UNA_ALICUOTA_100 = {
    "alicuotas": [{"id": 5, "rate": "21", "base": "82.64", "amount": "17.36"}],
    "lineas": [{"item_id": UNA_LINEA_100[0]["item_id"], "rate": "21", "net": "82.64", "iva": "17.36"}],
}


def doc_a(**overrides) -> dict:
    base = sumar_doc(
        comprobante_type="factura_a", number=7, total=Decimal("1333.32"),
        neto=Decimal("1128.10"), iva_amount=Decimal("205.22"),
        # asyncpg entrega jsonb como texto.
        iva_breakdown=json.dumps(DOS_ALICUOTAS),
        receptor_doc_tipo=80, receptor_doc_nro="30712345678",
        receptor_legal_name="Distribuidora Inventada SA",
        receptor_iva_condition="responsable_inscripto",
        receptor_address="Calle Falsa 123, Mendoza",
        arca_observaciones=None,
        emisor_snapshot=dict(RI_SNAPSHOT),
    )
    base.update(overrides)
    return base


def doc_b(**overrides) -> dict:
    base = sumar_doc(
        comprobante_type="factura_b", number=12, total=Decimal("100.00"),
        neto=Decimal("82.64"), iva_amount=Decimal("17.36"),
        iva_breakdown=json.dumps(UNA_ALICUOTA_100),
        receptor_doc_tipo=99, receptor_doc_nro=None, receptor_legal_name=None,
        receptor_iva_condition=None, receptor_address=None, arca_observaciones=None,
        emisor_snapshot=dict(RI_SNAPSHOT),
    )
    base.update(overrides)
    return base


def _view_a(**overrides):
    return _view(doc_a(**overrides), lines=DOS_LINEAS)


def _view_b(**overrides):
    return _view(doc_b(**overrides), lines=UNA_LINEA_100)


def _not_printable(doc, lines):
    from backend.services.fiscal.invoice_pdf import InvoiceNotPrintable

    with pytest.raises(InvoiceNotPrintable) as exc_info:
        _view(doc, lines=lines)
    return exc_info.value


def _flat(text: str) -> str:
    """El texto extraído sin saltos de renglón (las leyendas largas se parten)."""
    return " ".join(text.split())


class TestVistaFacturaA:

    def test_letra_codigo_y_emisor_responsable_inscripto(self):
        v = _view_a()

        assert (v.letter, v.code, v.title) == ("A", "001", "FACTURA")
        assert v.issuer_iva_legend == "IVA RESPONSABLE INSCRIPTO"
        assert v.filename == "factura-A-0003-00000007.pdf"

    def test_las_lineas_van_netas_y_con_su_alicuota(self):
        primera, segunda = _view_a().lines

        assert (primera.quantity, primera.unit_price, primera.iva_rate, primera.subtotal) == (
            "3", "$ 275,48", "21%", "$ 826,44")
        assert (segunda.unit_price, segunda.iva_rate, segunda.subtotal) == ("$ 301,66", "10,5%", "$ 301,66")

    def test_un_neto_unitario_que_no_divide_no_se_corta_en_dos_decimales(self):
        lines = (_item("11111111-0000-0000-0000-000000000004", "Tornillo", "3.000", "40.3333", "121.00"),)
        breakdown = {
            "alicuotas": [{"id": 5, "rate": "21", "base": "100.00", "amount": "21.00"}],
            "lineas": [{"item_id": lines[0]["item_id"], "rate": "21", "net": "100.00", "iva": "21.00"}],
        }
        v = _view(doc_a(total=Decimal("121.00"), neto=Decimal("100.00"), iva_amount=Decimal("21.00"),
                        iva_breakdown=breakdown), lines=lines)

        assert v.lines[0].unit_price == "$ 33,33333"

    def test_totales_neto_iva_por_alicuota_y_total(self):
        v = _view_a()

        assert v.total_rows == (
            ("Importe Neto Gravado:", "$ 1.128,10"),
            ("IVA 21%:", "$ 173,55"),
            ("IVA 10,5%:", "$ 31,67"),
        )
        assert v.total == "$ 1.333,32"
        assert v.transparency is None

    def test_receptor_completo(self):
        assert _view_a().receptor_lines == (
            "Distribuidora Inventada SA",
            "Domicilio: Calle Falsa 123, Mendoza",
            "CUIT: 30-71234567-8",
            "Condición frente al IVA: IVA Responsable Inscripto",
        )

    def test_a_un_responsable_inscripto_sin_observacion_no_lleva_leyenda(self):
        assert _view_a().legend is None

    def test_a_un_monotributista_lleva_la_leyenda(self):
        v = _view_a(receptor_iva_condition="monotributista")

        assert v.legend == LEYENDA_A_MONOTRIBUTO
        assert v.receptor_lines[-1] == "Condición frente al IVA: Responsable Monotributo"

    @pytest.mark.parametrize("observaciones", [
        [{"code": 10217, "message": "receptor en monotributo"}],
        json.dumps([{"code": 10217, "message": "receptor en monotributo"}]),
    ])
    def test_la_observacion_10217_manda_sobre_el_cliente_cargado(self, observaciones):
        v = _view_a(arca_observaciones=observaciones)

        assert v.legend == LEYENDA_A_MONOTRIBUTO
        assert v.receptor_lines[-1] == "Condición frente al IVA: IVA Responsable Inscripto"

    @pytest.mark.parametrize("observaciones", [[{"code": 10063, "message": "x"}], "no es json", [None]])
    def test_otra_observacion_o_una_ilegible_no_agregan_la_leyenda(self, observaciones):
        assert _view_a(arca_observaciones=observaciones).legend is None

    @pytest.mark.parametrize("overrides", [
        {"iva_breakdown": None},
        {"iva_breakdown": "{roto"},
        {"neto": None},
        {"iva_amount": None},
        {"iva_amount": Decimal("205.00")},                 # neto + IVA no da el total
        {"neto": Decimal("1128.00")},                      # las bases no suman el neto
        {"total": Decimal("1400.00")},
    ])
    def test_un_desglose_que_falta_o_no_suma_no_se_imprime(self, overrides):
        assert _not_printable(doc_a(**overrides), DOS_LINEAS).code == "invoice_lines_mismatch"

    def test_una_linea_sin_su_desglose_no_se_imprime(self):
        breakdown = {**DOS_ALICUOTAS, "lineas": DOS_ALICUOTAS["lineas"][:1]}

        assert _not_printable(doc_a(iva_breakdown=breakdown), DOS_LINEAS).code == "invoice_lines_mismatch"

    def test_una_linea_que_cambio_de_importe_no_se_imprime(self):
        lines = (DOS_LINEAS[0], {**DOS_LINEAS[1], "subtotal": Decimal("300.00")})

        assert _not_printable(doc_a(), lines).code == "invoice_lines_mismatch"

    @pytest.mark.parametrize("campo", ["receptor_legal_name", "receptor_address"])
    def test_sin_razon_social_o_domicilio_del_receptor_no_se_imprime(self, campo):
        exc = _not_printable(doc_a(**{campo: "  "}), DOS_LINEAS)

        assert exc.code == "invoice_receptor_incomplete"

    def test_el_qr_lleva_tipo_1(self):
        payload, _ = _qr_json(_view_a().qr_url)

        assert (payload["tipoCmp"], payload["tipoDocRec"], payload["nroDocRec"]) == (1, 80, 30712345678)


class TestVistaFacturaB:

    def test_letra_codigo_y_precios_finales(self):
        v = _view_b()

        assert (v.letter, v.code) == ("B", "006")
        (linea,) = v.lines
        assert (linea.unit_price, linea.subtotal, linea.iva_rate) == ("$ 100,00", "$ 100,00", None)
        assert v.total_rows == ()
        assert v.total == "$ 100,00"
        assert v.legend is None

    def test_transparencia_fiscal_con_el_iva_contenido(self):
        assert _view_b().transparency == (
            ("IVA Contenido:", "$ 17,36"),
            ("Otros Impuestos Nacionales Indirectos:", "$ 0,00"),
        )

    def test_sin_identificar_es_a_consumidor_final(self):
        assert _view_b().receptor_lines == ("A CONSUMIDOR FINAL",)

    def test_un_consumidor_final_con_dni_muestra_sus_datos(self):
        v = _view_b(receptor_doc_tipo=96, receptor_doc_nro="12345678",
                    receptor_legal_name="Persona Inventada", receptor_iva_condition="consumidor_final",
                    receptor_address="Pasaje Imaginario 9")

        assert v.receptor_lines == (
            "Persona Inventada",
            "Domicilio: Pasaje Imaginario 9",
            "DNI: 12.345.678",
            "Condición frente al IVA: Consumidor Final",
        )

    @pytest.mark.parametrize("overrides", [
        {"iva_amount": None},
        {"neto": Decimal("80.00")},                        # neto + IVA no da el total
        {"total": Decimal("90.00"), "neto": Decimal("72.64")},
    ])
    def test_un_desglose_que_falta_o_no_suma_no_se_imprime(self, overrides):
        assert _not_printable(doc_b(**overrides), UNA_LINEA_100).code == "invoice_lines_mismatch"

    def test_el_qr_a_consumidor_final(self):
        payload, _ = _qr_json(_view_b().qr_url)

        assert (payload["tipoCmp"], payload["tipoDocRec"], payload["nroDocRec"]) == (6, 99, 0)

    def test_el_qr_a_consumidor_final_con_dni(self):
        v = _view_b(receptor_doc_tipo=96, receptor_doc_nro="12345678",
                    receptor_legal_name="Persona Inventada", receptor_iva_condition="consumidor_final",
                    receptor_address="Pasaje Imaginario 9")

        payload, _ = _qr_json(v.qr_url)

        assert (payload["tipoCmp"], payload["tipoDocRec"], payload["nroDocRec"]) == (6, 96, 12345678)


class TestLaFacturaCNoSumaCampos:

    def test_la_vista_de_c_no_lleva_nada_de_a_ni_de_b(self):
        v = _view()

        assert (v.total_rows, v.legend, v.transparency) == ((), None, None)
        assert [line.iva_rate for line in v.lines] == [None]


def _ab_views():
    """Las variantes que se congelan como golden (y que se miraron renderizadas)."""
    largas = tuple(
        _item(f"22222222-0000-0000-0000-{i:012d}", f"Producto {i:02d}", "1.000", "121.00", "121.00")
        for i in range(60)
    )
    desglose_largas = {
        "alicuotas": [{"id": 5, "rate": "21", "base": "6000.00", "amount": "1260.00"}],
        "lineas": [{"item_id": li["item_id"], "rate": "21", "net": "100.00", "iva": "21.00"} for li in largas],
    }
    largo = {"total": Decimal("7260.00"), "neto": Decimal("6000.00"), "iva_amount": Decimal("1260.00"),
             "iva_breakdown": desglose_largas}
    return {
        "a_dos_alicuotas": _view_a(),
        "a_leyenda_por_10217": _view_a(arca_observaciones=[{"code": 10217, "message": "monotributo"}]),
        "a_homologacion": _view_a(emisor_snapshot={**RI_SNAPSHOT, "ambiente": "homologacion"}),
        "a_60_lineas": _view(doc_a(**largo, receptor_iva_condition="monotributista"), lines=largas),
        "b_consumidor_final": _view_b(),
        "b_60_lineas_duplicado": _view(doc_b(**largo), lines=largas, copy="duplicado"),
    }


class TestRenderAyB:

    @pytest.mark.parametrize("name,pages", [
        ("a_dos_alicuotas", 1), ("a_leyenda_por_10217", 1), ("a_homologacion", 1), ("b_consumidor_final", 1),
    ])
    def test_una_factura_corta_entra_en_una_pagina(self, name, pages):
        assert _pdf_text(_render(_ab_views()[name]))[1] == pages

    def test_texto_de_la_factura_a(self):
        text, _ = _pdf_text(_render(_view_a()))
        flat = _flat(text)

        for esperado in (
            "ORIGINAL", "A", "COD. 001", "IVA RESPONSABLE INSCRIPTO", "Distribuidora Inventada SA",
            "Domicilio: Calle Falsa 123, Mendoza", "CUIT: 30-71234567-8", "Importe Neto Gravado:",
            "$ 1.128,10", "IVA 21%:", "$ 173,55", "IVA 10,5%:", "$ 31,67", "Importe Total:", "$ 1.333,32",
            "Alíc.", CAE, "Comprobante Autorizado",
        ):
            assert esperado in flat, esperado
        assert "Régimen de Transparencia" not in flat
        assert "crédito fiscal" not in flat
        assert "SIN VALIDEZ FISCAL" not in flat

    def test_la_leyenda_al_monotributista_se_imprime(self):
        flat = _flat(_pdf_text(_render(_view_a(receptor_iva_condition="monotributista")))[0])

        assert LEYENDA_A_MONOTRIBUTO in flat

    def test_texto_de_la_factura_b(self):
        flat = _flat(_pdf_text(_render(_view_b()))[0])

        for esperado in (
            "B", "COD. 006", "A CONSUMIDOR FINAL", "Importe Total:", "$ 100,00",
            "Régimen de Transparencia Fiscal al Consumidor (Ley 27.743)", "IVA Contenido:", "$ 17,36",
            "Otros Impuestos Nacionales Indirectos:", "$ 0,00",
        ):
            assert esperado in flat, esperado
        for prohibido in ("Neto Gravado", "IVA 21%", "Alíc.", "Subtotal:", "$ 82,64"):
            assert prohibido not in flat, prohibido

    def test_homologacion_lleva_la_marca_de_agua(self):
        flat = _flat(_pdf_text(_render(_ab_views()["a_homologacion"]))[0])

        assert "SIN VALIDEZ FISCAL" in flat

    @pytest.mark.parametrize("name", ["a_60_lineas", "b_60_lineas_duplicado"])
    def test_60_lineas_totales_y_cae_juntos_en_la_ultima_pagina(self, name):
        pdf = _render(_ab_views()[name])
        reader = _pypdf().PdfReader(io.BytesIO(pdf))
        ultima = _flat(reader.pages[-1].extract_text())

        assert len(reader.pages) >= 2
        assert "Producto 59" in _flat(_pdf_text(pdf)[0])
        assert "Importe Total:" in ultima and "Comprobante Autorizado" in ultima
        marca = "Ley 27.618" if name.startswith("a_") else "IVA Contenido:"
        assert marca in ultima.replace("Ley Nº 27.618", "Ley 27.618")

    def test_con_la_marca_de_la_cuenta(self):
        pdf = _render(_view_a(), _brand(preset="azul", logo=_logo(), **FULL_CONTACT))
        text, pages = _pdf_text(pdf)

        assert pages == 1 and _images(pdf) == 1
        assert "ventas@negocio.com.ar" in text
        assert any(e[0] == "rect" and e[3] == BLUE for e in _events(pdf)[0])


# Golden de A y B. El renglón del pie ("… Página 1/1") usa el alias `{nb}` de
# fpdf2, cuyo corrimiento en `x` depende de la versión instalada (es la causa de
# los fallos locales conocidos de los golden de C). En estos golden esa línea se
# fija por texto, `y` y cuerpo, sin la `x`; todo lo demás, al punto.
_GOLDEN_AB_PATH = pathlib.Path(__file__).parent / "fixtures" / "invoice_pdf_ab_layout.json"


def _is_footer(item: list) -> bool:
    return "Página " in item[0]


def _without_footer_x(layout: list[list[list]]) -> list[list[list]]:
    return [[[t, 0.0 if _is_footer([t]) else x, y, s] for t, x, y, s in page] for page in layout]


class TestGoldenAyB:

    @pytest.mark.parametrize("name", [
        "a_dos_alicuotas", "a_leyenda_por_10217", "a_homologacion", "a_60_lineas",
        "b_consumidor_final", "b_60_lineas_duplicado",
    ])
    def test_el_render_conserva_texto_y_posiciones(self, name):
        golden = json.loads(_GOLDEN_AB_PATH.read_text(encoding="utf-8"))
        actual = _layout(_render(_ab_views()[name]))

        assert _same_layout(_without_footer_x(actual), _without_footer_x(golden[name]))
        assert any(_is_footer(item) for item in actual[-1])
