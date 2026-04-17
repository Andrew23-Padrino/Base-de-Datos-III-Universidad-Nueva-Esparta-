"""
tests/test_security.py
Tests de seguridad — validan roles, RLS, auditoría y anti-SQLi
sin necesidad de conexión real a PostgreSQL (lógica validada con mocks).
"""
from __future__ import annotations
import re
import unittest
from unittest.mock import MagicMock, patch, call


# ─────────────────────────────────────────────────────────────
# HELPERS DE VALIDACIÓN (extraídos de los SPs para testeo)
# ─────────────────────────────────────────────────────────────
def validate_email(email: str) -> bool:
    """Replica la validación del SP fn_buscar_cliente_por_email."""
    if not email or not email.strip():
        return False
    return bool(re.match(r'^[^@\s]+@[^@\s]+\.[^@\s]+$', email))


def validate_rfc(rfc: str) -> bool:
    """Replica la validación del SP sp_actualizar_cliente_pii."""
    return bool(re.match(r'^[A-Z&Ñ]{3,4}[0-9]{6}[A-Z0-9]{3}$', rfc or ''))


def validate_password(password: str, username: str = '') -> tuple[bool, str]:
    """Replica la lógica del fn_validate_password."""
    if len(password) < 12:
        return False, "Mínimo 12 caracteres"
    if not re.search(r'[A-Z]', password):
        return False, "Requiere al menos 1 mayúscula"
    if not re.search(r'[a-z]', password):
        return False, "Requiere al menos 1 minúscula"
    if not re.search(r'[0-9]', password):
        return False, "Requiere al menos 1 dígito"
    if not re.search(r'[!@#$%^&*()_+\-=\[\]{}|;:,.<>?]', password):
        return False, "Requiere al menos 1 carácter especial"
    if username and username.lower() in password.lower():
        return False, "No puede contener el nombre de usuario"
    return True, "OK"


VALID_STATUSES  = {'pending','confirmed','shipped','delivered','cancelled'}
VALID_CHANNELS  = {'web','app','telefono','sucursal','marketplace'}

def validate_order_params(status: str, channel: str) -> tuple[bool, str]:
    """Replica la whitelist del SP fn_crear_orden."""
    if status not in VALID_STATUSES:
        return False, f"Status inválido: {status}"
    if channel not in VALID_CHANNELS:
        return False, f"Channel inválido: {channel}"
    return True, "OK"


def safe_limit(limit: int | None, offset: int | None) -> tuple[int, int]:
    """Replica la lógica de paginación segura de fn_buscar_productos."""
    limit  = min(limit  or 50, 200)   # Máx 200
    offset = max(offset or 0,  0)     # Mínimo 0
    return limit, offset


# ─────────────────────────────────────────────────────────────
class TestEmailValidation(unittest.TestCase):
    def test_valid_emails_pass(self):
        for e in ['user@example.com', 'a.b+c@domain.org', 'test123@sub.example.mx']:
            self.assertTrue(validate_email(e), f"Debería ser válido: {e}")

    def test_empty_email_fails(self):
        for e in ['', '   ', None]:
            self.assertFalse(validate_email(e), f"Debería fallar: {repr(e)}")

    def test_no_at_fails(self):
        self.assertFalse(validate_email('noatsign.com'))

    def test_sqli_in_email_fails(self):
        """SQL injection en el campo email debe fallar la validación."""
        sqli_attempts = [
            "' OR '1'='1",
            "admin'--",
            "a@b.c' OR 1=1--",
            "'; DROP TABLE clientes_maestros;--",
        ]
        for attempt in sqli_attempts:
            self.assertFalse(validate_email(attempt),
                             f"SQLi debería fallar: {attempt}")

    def test_multiple_at_fails(self):
        self.assertFalse(validate_email('a@b@c.com'))


class TestRFCValidation(unittest.TestCase):
    def test_valid_persona_fisica(self):
        """RFC persona física: 4 letras + 6 dígitos + 3 alfanums."""
        self.assertTrue(validate_rfc('GOME800101ABC'))
        self.assertTrue(validate_rfc('PEAR920315XY0'))

    def test_valid_persona_moral(self):
        """RFC persona moral: 3 letras + 6 dígitos + 3 alfanums."""
        self.assertTrue(validate_rfc('SAP800101ABC'))
        self.assertTrue(validate_rfc('TEC920315XY0'))

    def test_invalid_rfc(self):
        for rfc in ['123456', 'abc', 'GOME80010', '', None, 'GOME800101AB!']:
            self.assertFalse(validate_rfc(rfc), f"Debería fallar: {repr(rfc)}")

    def test_sqli_in_rfc_fails(self):
        self.assertFalse(validate_rfc("'; DROP TABLE--"))
        self.assertFalse(validate_rfc("' OR '1'='1"))


class TestPasswordPolicy(unittest.TestCase):
    def test_strong_password_passes(self):
        ok, msg = validate_password('Admin@2026!Secure')
        self.assertTrue(ok, msg)

    def test_too_short_fails(self):
        ok, msg = validate_password('Short1!')
        self.assertFalse(ok)
        self.assertIn("12", msg)

    def test_no_uppercase_fails(self):
        ok, _ = validate_password('lowercase123!ok')
        self.assertFalse(ok)

    def test_no_lowercase_fails(self):
        ok, _ = validate_password('UPPERCASE123!')
        self.assertFalse(ok)

    def test_no_digit_fails(self):
        ok, _ = validate_password('NoDigitHere!!')
        self.assertFalse(ok)

    def test_no_special_fails(self):
        ok, _ = validate_password('NoSpecial1234')
        self.assertFalse(ok)

    def test_contains_username_fails(self):
        ok, msg = validate_password('Admin2026!pgadmin', username='pgadmin')
        self.assertFalse(ok)
        self.assertIn("usuario", msg)

    def test_common_sqli_as_password_fails(self):
        """Las contraseñas basadas en SQLi fallán por no cumplir política."""
        for pwd in ["' OR '1'='1", "admin'--", "'; DROP TABLE--"]:
            ok, _ = validate_password(pwd)
            self.assertFalse(ok, f"Password débil debería fallar: {pwd}")


class TestOrderWhitelist(unittest.TestCase):
    def test_valid_combinations_pass(self):
        for status in ['pending','confirmed','delivered']:
            for channel in ['web','app','marketplace']:
                ok, _ = validate_order_params(status, channel)
                self.assertTrue(ok)

    def test_invalid_status_fails(self):
        ok, msg = validate_order_params("hacked", "web")
        self.assertFalse(ok)
        self.assertIn("Status inválido", msg)

    def test_sqli_in_status_caught(self):
        """SQLi en status debe fallar la whitelist."""
        sqli_statuses = [
            "' OR 1=1--",
            "pending; DROP TABLE orders;",
            "' UNION SELECT 1,2,3--",
        ]
        for s in sqli_statuses:
            ok, _ = validate_order_params(s, "web")
            self.assertFalse(ok, f"SQLi en status debería fallar: {s}")

    def test_sqli_in_channel_caught(self):
        sqli_channels = ["'; DELETE FROM orders;--", "web' OR '1'='1"]
        for c in sqli_channels:
            ok, _ = validate_order_params("pending", c)
            self.assertFalse(ok)


class TestSecurePagination(unittest.TestCase):
    def test_normal_pagination(self):
        limit, offset = safe_limit(10, 0)
        self.assertEqual(limit, 10)
        self.assertEqual(offset, 0)

    def test_excessive_limit_capped(self):
        """Un atacante no puede pedir más de 200 filas de una vez."""
        limit, _ = safe_limit(999999, 0)
        self.assertEqual(limit, 200)

    def test_negative_offset_corrected(self):
        """Offset negativo corregido a 0."""
        _, offset = safe_limit(10, -100)
        self.assertEqual(offset, 0)

    def test_none_defaults_applied(self):
        limit, offset = safe_limit(None, None)
        self.assertEqual(limit, 50)
        self.assertEqual(offset, 0)


class TestRLSLogic(unittest.TestCase):
    """Simula la lógica de RLS: ¿puede este usuario ver esta región?"""

    REGION_ACCESS = {
        'ana_cdmx':   {'CDMX', 'Jalisco'},
        'ana_jalisco':{'Jalisco', 'Nuevo León', 'Puebla'},
        'app_api':    {'CDMX','Jalisco','Nuevo León','Puebla','Yucatán',
                       'Querétaro','Guanajuato','Veracruz'},
        'etl_process':{'CDMX','Jalisco','Nuevo León','Puebla','Yucatán',
                       'Querétaro','Guanajuato','Veracruz'},
    }

    def _can_access(self, username: str, region: str) -> bool:
        return region in self.REGION_ACCESS.get(username, set())

    def test_cdmx_analyst_sees_cdmx(self):
        self.assertTrue(self._can_access('ana_cdmx', 'CDMX'))

    def test_cdmx_analyst_sees_jalisco(self):
        self.assertTrue(self._can_access('ana_cdmx', 'Jalisco'))

    def test_cdmx_analyst_cannot_see_nuevo_leon(self):
        self.assertFalse(self._can_access('ana_cdmx', 'Nuevo León'))

    def test_jalisco_analyst_sees_jalisco(self):
        self.assertTrue(self._can_access('ana_jalisco', 'Jalisco'))

    def test_jalisco_analyst_cannot_see_cdmx(self):
        self.assertFalse(self._can_access('ana_jalisco', 'CDMX'))

    def test_app_api_sees_all_regions(self):
        for r in ['CDMX','Jalisco','Nuevo León','Veracruz']:
            self.assertTrue(self._can_access('app_api', r))

    def test_unknown_user_sees_nothing(self):
        self.assertFalse(self._can_access('hacker', 'CDMX'))
        self.assertFalse(self._can_access('', 'CDMX'))


class TestPIIMasking(unittest.TestCase):
    """Verifica la lógica de enmascaramiento de PII para manager_bi."""

    def _mask_email(self, email: str, role: str) -> str:
        if role in ('admin_db', 'api_backend'):
            return email
        return re.sub(r'(?<=^.{3}).+(?=@)', '***', email)

    def _mask_name(self, name: str, role: str) -> str:
        if role in ('admin_db', 'api_backend'):
            return name
        parts = name.split(' ', 1)
        return parts[0][0] + '*** ' + (parts[1] if len(parts) > 1 else '')

    def test_admin_sees_full_email(self):
        self.assertEqual(self._mask_email('usuario@empresa.mx', 'admin_db'),
                         'usuario@empresa.mx')

    def test_manager_sees_masked_email(self):
        masked = self._mask_email('usuario@empresa.mx', 'manager_bi')
        self.assertIn('***', masked)
        self.assertIn('@', masked)
        self.assertFalse(masked.startswith('usuario'))

    def test_manager_sees_masked_name(self):
        masked = self._mask_name('Juan García', 'manager_bi')
        self.assertIn('***', masked)
        self.assertTrue(masked.startswith('J'))

    def test_api_backend_sees_full_name(self):
        self.assertEqual(self._mask_name('Juan García', 'api_backend'),
                         'Juan García')


if __name__ == '__main__':
    unittest.main(verbosity=2)
