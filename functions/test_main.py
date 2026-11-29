import datetime
import json
import unittest
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import requests
from firebase_admin import auth

try:
    from . import main
except ImportError:
    import main


class AccountDeletionTests(unittest.TestCase):
    def _query_with_documents(self, *documents):
        query = MagicMock()
        limited_query = query.limit.return_value
        limited_query.stream.side_effect = [list(documents), []]
        return query

    def _services(self, *, missing_auth_user=False):
        db = MagicMock()
        collections = {}

        for name in main.ACCOUNT_DATA_COLLECTIONS:
            collection = MagicMock()
            document = MagicMock()
            collection.where.return_value = self._query_with_documents(document)
            collections[name] = collection

        settings_document = MagicMock()
        nested_settings = self._query_with_documents(settings_document)
        user_ref = MagicMock()
        user_ref.collection.return_value = nested_settings
        user_ref.get.return_value.exists = True
        users = MagicMock()
        users.document.return_value = user_ref
        collections["users"] = users

        legacy_settings_ref = MagicMock()
        legacy_settings_ref.get.return_value.exists = True
        legacy_settings = MagicMock()
        legacy_settings.document.return_value = legacy_settings_ref
        collections["settings"] = legacy_settings

        verification_ref = MagicMock()
        verification_ref.get.return_value.exists = not missing_auth_user
        collections[main.VERIFICATION_EMAIL_STATE_COLLECTION] = MagicMock(
            **{"document.return_value": verification_ref}
        )

        db.collection.side_effect = lambda name: collections[name]

        firestore_service = MagicMock()
        firestore_service.client.return_value = db

        blobs = [MagicMock(), MagicMock()]
        bucket = MagicMock()
        bucket.list_blobs.return_value = blobs
        storage_service = MagicMock()
        storage_service.bucket.return_value = bucket

        class UserNotFoundError(Exception):
            pass

        auth_service = MagicMock()
        auth_service.UserNotFoundError = UserNotFoundError
        if missing_auth_user:
            auth_service.delete_user.side_effect = UserNotFoundError()

        return db, collections, user_ref, legacy_settings_ref, blobs, (
            firestore_service,
            storage_service,
            auth_service,
        )

    def test_deletes_all_user_resources_before_auth_user(self):
        (
            db,
            collections,
            user_ref,
            legacy_settings_ref,
            blobs,
            services,
        ) = self._services()
        firestore_service, storage_service, auth_service = services

        with (
            patch.object(main, "_firestore", return_value=firestore_service),
            patch.object(main, "_storage", return_value=storage_service),
            patch.object(main, "_auth", return_value=auth_service),
        ):
            result = main._delete_account_resources("user-123")

        self.assertEqual(result["deletedDocuments"], 10)
        self.assertEqual(result["deletedStorageObjects"], 2)
        for name in main.ACCOUNT_DATA_COLLECTIONS:
            collections[name].where.assert_called_once_with(
                "userId", "==", "user-123"
            )
        user_ref.collection.assert_called_once_with("settings")
        legacy_settings_ref.delete.assert_called_once_with()
        verification = collections[main.VERIFICATION_EMAIL_STATE_COLLECTION]
        verification.document.assert_called_once_with("user-123")
        verification.document.return_value.delete.assert_called_once_with()
        for blob in blobs:
            blob.delete.assert_called_once_with()
        user_ref.delete.assert_called_once_with()
        auth_service.delete_user.assert_called_once_with("user-123")
        self.assertEqual(db.batch.call_count, len(main.ACCOUNT_DATA_COLLECTIONS) + 1)

    def test_retry_is_successful_when_auth_user_is_already_missing(self):
        *_, services = self._services(missing_auth_user=True)
        firestore_service, storage_service, auth_service = services

        with (
            patch.object(main, "_firestore", return_value=firestore_service),
            patch.object(main, "_storage", return_value=storage_service),
            patch.object(main, "_auth", return_value=auth_service),
        ):
            result = main._delete_account_resources("user-123")

        self.assertEqual(result["deletedDocuments"], 9)
        self.assertEqual(result["deletedStorageObjects"], 2)


class VerificationEmailTests(unittest.TestCase):
    def setUp(self):
        self.firestore = MagicMock()
        self.firestore.transactional.side_effect = lambda function: function
        self.db = self.firestore.client.return_value
        self.ref = self.db.collection.return_value.document.return_value
        self.state = {}
        self.ref.get.return_value.to_dict.side_effect = lambda: self.state
        self.transaction = self.db.transaction.return_value
        self.transaction.set.side_effect = lambda ref, data: self.state.update(data)
        self.ref.update.side_effect = lambda data, **kwargs: self.state.update(data)
        self.ref.delete.side_effect = lambda **kwargs: self.state.clear()

        self.user = SimpleNamespace(email="user@example.com", email_verified=False)
        self.auth = MagicMock(
            wraps=auth,
            TooManyAttemptsTryLaterError=auth.TooManyAttemptsTryLaterError,
        )
        self.auth.get_user.return_value = self.user
        self.auth.generate_email_verification_link.return_value = "https://example.com/verify"
        self.enterContext(patch.object(main, "_firestore", return_value=self.firestore))
        self.enterContext(patch.object(main, "_auth", return_value=self.auth))
        self.enterContext(patch.object(main, "_verified_uid", return_value="user-123"))
        self.deliver = self.enterContext(patch.object(main, "_send_resend_email"))

    def _request(self):
        request = main.https_fn.Request.from_values(
            method="POST", json={"url": "https://example.com/login"}
        )
        response = main.send_verification_email_http(request)
        return response, json.loads(response.get_data())

    def test_duplicate_returns_retry_delay_then_allows_resend(self):
        response, payload = self._request()
        self.assertEqual(response.status_code, 200)
        self.assertEqual(payload["retryAfterSeconds"], 60)

        response, payload = self._request()
        self.assertEqual(response.status_code, 429)
        self.assertEqual(payload["code"], "verification-email-recently-sent")
        self.assertEqual(payload["retryAfterSeconds"], 60)
        self.assertEqual(response.headers["Retry-After"], "60")
        self.deliver.assert_called_once()

        self.state["retryAt"] -= datetime.timedelta(seconds=61)
        response, _ = self._request()
        self.assertEqual(response.status_code, 200)
        self.assertEqual(self.deliver.call_count, 2)

    def test_concurrent_request_reports_send_in_progress(self):
        def check_duplicate(**kwargs):
            response, payload = self._request()
            self.assertEqual(response.status_code, 429)
            self.assertEqual(payload["code"], "verification-email-in-progress")
            self.assertEqual(payload["retryAfterSeconds"], 5)

        self.deliver.side_effect = check_duplicate
        response, _ = self._request()
        self.assertEqual(response.status_code, 200)
        self.deliver.assert_called_once()

    def test_delivery_failure_releases_reservation(self):
        self.deliver.side_effect = requests.ConnectionError("unreachable")
        response, payload = self._request()
        self.assertEqual(response.status_code, 500)
        self.assertEqual(payload["code"], "verification-email-send-failed")
        self.ref.delete.assert_called_once_with(option=self.db.write_option.return_value)
        self.assertEqual(self.state, {})

        self.deliver.side_effect = None
        response, _ = self._request()
        self.assertEqual(response.status_code, 200)

    def test_provider_retry_has_its_own_code_and_delay(self):
        upstream = requests.Response()
        upstream.status_code = 429
        upstream.headers["Retry-After"] = "12"
        self.deliver.side_effect = requests.HTTPError(response=upstream)
        response, payload = self._request()
        self.assertEqual(response.status_code, 429)
        self.assertEqual(payload["code"], "verification-email-rate-limited")
        self.assertEqual(payload["retryAfterSeconds"], 12)
        self.assertEqual(self.state, {})

    def test_link_generation_rate_limit_is_reported_as_retryable(self):
        self.auth.generate_email_verification_link.side_effect = (
            auth.TooManyAttemptsTryLaterError("Too many attempts")
        )
        response, payload = self._request()
        self.assertEqual(response.status_code, 429)
        self.assertEqual(payload["code"], "verification-email-rate-limited")
        self.assertEqual(payload["retryAfterSeconds"], 60)
        self.deliver.assert_not_called()

    def test_verified_user_does_not_get_another_email(self):
        self.user.email_verified = True
        response, payload = self._request()
        self.assertEqual(response.status_code, 200)
        self.assertTrue(payload["alreadyVerified"])
        self.deliver.assert_not_called()


if __name__ == "__main__":
    unittest.main()
