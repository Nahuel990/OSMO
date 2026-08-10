"""
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
"""

import base64
import shutil
import tempfile
import unittest

from jwcrypto import jwe, jwk
from jwcrypto.common import json_encode
import yaml

from src.lib.utils import osmo_errors
from src.utils.secret_manager import Encrypted, SecretManager


class SecretManagerMekValidationTest(unittest.TestCase):

    def setUp(self) -> None:
        self.temporary_directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.temporary_directory)
        self.mek_file = f'{self.temporary_directory}/mek.yaml'

    @staticmethod
    def _encoded_key(key_id: str = 'key1') -> str:
        key = jwk.JWK.generate(kty='oct', size=256, kid=key_id)
        return base64.b64encode(key.export().encode('utf-8')).decode('ascii')

    def _write_config(self, config: object) -> None:
        with open(self.mek_file, 'w', encoding='utf-8') as file_pointer:
            yaml.safe_dump(config, file_pointer)

    def _create_manager(self) -> SecretManager:
        return SecretManager(
            self.mek_file,
            read_uek=lambda _user_id, _key_id: '',
            write_uek=lambda _user_id, _key_id, _new_key, _old_key: None,
            read_current_kid=lambda _user_id: '',
            add_user=lambda _user_id, _keys: None,
        )

    def test_loads_current_and_retained_meks(self) -> None:
        self._write_config({
            'currentMek': 'key2',
            'meks': {
                'key1': self._encoded_key('key1'),
                'key2': self._encoded_key('key2'),
            },
        })

        manager = self._create_manager()

        self.assertEqual(manager.current_mek_id, 'key2')
        self.assertEqual(set(manager.meks), {'key1', 'key2'})
        self.assertEqual(manager.get_mek('key1').get('kid'), 'key1')

    def test_rotation_decrypts_with_retained_mek_and_reencrypts(self) -> None:
        old_mek = jwk.JWK.generate(kty='oct', size=256, kid='mek1')
        current_mek = jwk.JWK.generate(kty='oct', size=256, kid='mek2')
        self._write_config({
            'currentMek': 'mek2',
            'meks': {
                'mek1': base64.b64encode(old_mek.export().encode('utf-8')).decode('ascii'),
                'mek2': base64.b64encode(current_mek.export().encode('utf-8')).decode('ascii'),
            },
        })
        old_user_key = jwk.JWK.generate(kty='oct', size=256, kid='user-key1')
        current_user_key = jwk.JWK.generate(kty='oct', size=256, kid='user-key2')

        def encrypt_key(key: jwk.JWK, mek: jwk.JWK) -> str:
            token = jwe.JWE(
                key.export().encode('utf-8'),
                json_encode({'alg': 'A256GCMKW', 'enc': 'A256GCM', 'kid': mek.key_id}),
            )
            token.add_recipient(mek)
            return token.serialize(True)

        encrypted_user_keys = {
            'user-key1': encrypt_key(old_user_key, old_mek),
            'user-key2': encrypt_key(current_user_key, current_mek),
        }
        rewritten_user_keys: list[str] = []
        rewritten_secrets: list[str] = []
        manager = SecretManager(
            self.mek_file,
            read_uek=lambda _user_id, key_id: encrypted_user_keys[key_id],
            write_uek=lambda _user_id, _key_id, new_key, _old_key: (
                rewritten_user_keys.append(new_key)),
            read_current_kid=lambda _user_id: 'user-key2',
            add_user=lambda _user_id, _keys: None,
        )
        encrypted_secret = jwe.JWE(
            b'credential-value',
            json_encode({
                'alg': 'A256GCMKW',
                'enc': 'A256GCM',
                'kid': old_user_key.key_id,
            }),
        )
        encrypted_secret.add_recipient(old_user_key)

        decrypted = manager.decrypt(
            Encrypted(encrypted_secret.serialize(True)),
            'user1',
            rewritten_secrets.append,
        )

        self.assertEqual(decrypted.value, 'credential-value')
        self.assertEqual(len(rewritten_user_keys), 1)
        self.assertEqual(len(rewritten_secrets), 1)

    def test_rejects_missing_current_mek(self) -> None:
        self._write_config({'meks': {'key1': self._encoded_key()}})

        with self.assertRaisesRegex(osmo_errors.OSMOError, 'currentMek'):
            self._create_manager()

    def test_rejects_current_mek_not_retained(self) -> None:
        self._write_config({
            'currentMek': 'key2',
            'meks': {'key1': self._encoded_key('key1')},
        })

        with self.assertRaisesRegex(osmo_errors.OSMOError, 'not present'):
            self._create_manager()

    def test_rejects_invalid_base64_without_exposing_value(self) -> None:
        invalid_value = 'not-a-secret-key'
        self._write_config({
            'currentMek': 'key1',
            'meks': {'key1': invalid_value},
        })

        with self.assertRaises(osmo_errors.OSMOError) as context:
            self._create_manager()

        self.assertNotIn(invalid_value, str(context.exception))

    def test_rejects_non_ascii_base64_without_exposing_value(self) -> None:
        invalid_value = 'not-ascii-☃'
        self._write_config({
            'currentMek': 'key1',
            'meks': {'key1': invalid_value},
        })

        with self.assertRaises(osmo_errors.OSMOError) as context:
            self._create_manager()

        self.assertNotIn(invalid_value, str(context.exception))

    def test_rejects_jwk_identifier_mismatch(self) -> None:
        self._write_config({
            'currentMek': 'key1',
            'meks': {'key1': self._encoded_key('different')},
        })

        with self.assertRaisesRegex(osmo_errors.OSMOError, 'does not match'):
            self._create_manager()

    def test_rejects_asymmetric_mek(self) -> None:
        asymmetric_key = jwk.JWK.generate(kty='RSA', size=2048, kid='key1')
        self._write_config({
            'currentMek': 'key1',
            'meks': {
                'key1': base64.b64encode(
                    asymmetric_key.export().encode('utf-8')).decode('ascii'),
            },
        })

        with self.assertRaisesRegex(osmo_errors.OSMOError, 'symmetric key'):
            self._create_manager()

    def test_rejects_undersized_symmetric_mek(self) -> None:
        undersized_key = jwk.JWK.generate(kty='oct', size=128, kid='key1')
        self._write_config({
            'currentMek': 'key1',
            'meks': {
                'key1': base64.b64encode(
                    undersized_key.export().encode('utf-8')).decode('ascii'),
            },
        })

        with self.assertRaisesRegex(osmo_errors.OSMOError, 'invalid key size'):
            self._create_manager()

    def test_rejects_invalid_yaml(self) -> None:
        with open(self.mek_file, 'w', encoding='utf-8') as file_pointer:
            file_pointer.write('currentMek: [unterminated')

        with self.assertRaisesRegex(osmo_errors.OSMOError, 'not valid YAML'):
            self._create_manager()

    def test_rejects_non_mapping_yaml(self) -> None:
        self._write_config(['not', 'a', 'mapping'])

        with self.assertRaisesRegex(osmo_errors.OSMOError, 'must contain a mapping'):
            self._create_manager()


if __name__ == '__main__':
    unittest.main()
