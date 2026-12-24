"""Synthetic protocol tests only: sockets blocked, no private media, no paid calls."""
import base64
from dataclasses import replace
import json
import struct
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request
import zlib

import enrichment_providers as providers


def png_chunk(kind, data):
    return struct.pack('>I', len(data))+kind+data+struct.pack('>I', zlib.crc32(kind+data)&0xffffffff)


def png(extra=b'', width=1):
    return (b'\x89PNG\r\n\x1a\n'+png_chunk(b'IHDR', struct.pack('>IIBBBBB', width, 1, 8, 2, 0, 0, 0))
            +extra+png_chunk(b'IDAT', zlib.compress(b'\x00\x00\x00\x00'))+png_chunk(b'IEND', b''))


def jpeg(extra=b''):
    # Minimal synthetic container; not used for any decoder/inference claim.
    def segment(marker, data):
        return b'\xff'+bytes([marker])+struct.pack('>H', len(data)+2)+data
    return (b'\xff\xd8'+extra+segment(0xc0, b'\x08\x00\x01\x00\x01\x01\x01\x11\x00')
            +segment(0xda, b'\x01\x01\x00\x00\x3f\x00')+b'\x00\xff\xd9')


def synthetic_image(data=None, mime='image/png'):
    return providers.SanitizedImage(data=png() if data is None else data, mime_type=mime,
            derivative_id='synthetic-thumbnail', source_fingerprint='a'*64, transform='synthetic 1x1; metadata-free')


def profile(adapter='openai_compatible', locality='cloud', upload=False, **changes):
    result = {'id': 'test-provider', 'name': 'Synthetic provider', 'adapter': adapter,
              'endpoint': ('https://generativelanguage.googleapis.com/v1beta' if adapter == 'gemini'
                           else 'https://dashscope.aliyuncs.com/compatible-mode/v1') if locality == 'cloud' else 'http://127.0.0.1:8081/v1',
              'model': 'synthetic-model', 'credentialEnv': 'SYNTHETIC_KEY' if locality == 'cloud' else '',
              'locality': locality, 'capabilities': ['text', 'vision', 'embedding'], 'allowMediaUpload': upload}
    result.update(changes)
    return result


def settings(item=None, enabled=True):
    item = item or profile()
    return {'format': providers.SETTINGS_FORMAT, 'profiles': [item],
            'routes': {cap: item['id'] for cap in item['capabilities']}, 'runtime': {'executionEnabled': enabled}}


def visual_value():
    return {'description': 'Synthetic black pixel.', **{key: [] for key in providers.VISUAL_SCHEMA['required'] if key != 'description'}}


def oa_response(text='ok', finish='stop', **extra):
    return {'model': 'synthetic-model-revision', 'choices': [{'message': {'content': text}, 'finish_reason': finish}],
            'usage': {'prompt_tokens': 3, 'completion_tokens': 2, 'total_tokens': 5}, **extra}


class FakeTransport:
    def __init__(self, response=None, status=200, error=None):
        self.requests = []
        self.response = response if response is not None else oa_response()
        self.status = status
        self.error = error

    def send(self, request):
        self.requests.append(request)
        if self.error:
            raise self.error
        body = self.response if isinstance(self.response, bytes) else json.dumps(self.response).encode()
        return providers.TransportResponse(self.status, body)


class ProviderTests(unittest.TestCase):
    def setUp(self):
        # A regression cannot accidentally issue a real HTTP request during tests.
        patcher = patch('socket.socket.connect', side_effect=AssertionError('No network in synthetic tests'))
        patcher.start()
        self.addCleanup(patcher.stop)

    def router(self, item=None, response=None, status=200, enabled=True, environment=None):
        fake = FakeTransport(response, status)
        router = providers.ProviderRouter.from_settings(settings(item, enabled), transport=fake,
                    environment={'SYNTHETIC_KEY': 'synthetic-secret-never-real'} if environment is None else environment)
        return router, fake

    def test_configuration_route_info_and_disabled_invocation_do_no_io(self):
        class UnreadableEnvironment(dict):
            def get(self, key, default=None):
                raise AssertionError('Disabled execution must not inspect credentials')
        router, fake = self.router(enabled=False, environment=UnreadableEnvironment())
        info = router.route_info('text')
        self.assertFalse(info['executionEnabled'])
        for result in [router.text('synthetic', invocation_granted=True),
                       router.describe_image('synthetic', synthetic_image(), invocation_granted=True),
                       router.embed(['synthetic'], invocation_granted=True)]:
            self.assertEqual(result.error_code, 'execution_disabled')
            self.assertFalse(result.provenance['requestSent'])
        self.assertFalse(fake.requests)
        config = settings(); config.pop('runtime')
        self.assertFalse(providers.ProviderRouter(config).execution_enabled)

    def test_grant_is_required_per_invocation(self):
        router, fake = self.router()
        self.assertEqual(router.text('synthetic').error_code, 'invocation_not_granted')
        self.assertEqual(router.embed(['synthetic'], invocation_granted=1).error_code, 'invocation_not_granted')
        self.assertEqual(router.describe_image('synthetic', synthetic_image()).error_code, 'invocation_not_granted')
        self.assertFalse(fake.requests)

    def test_unknown_capabilities_inline_secrets_and_fields_are_rejected(self):
        for change in [{'capabilities': ['face_clustering']}, {'apiKey': 'must-never-be-saved'},
                       {'extraBody': {}}, {'credentialEnv': 'sk-not-an-env-name'}, {'adapter': {}}]:
            with self.assertRaises(providers.ConfigurationError):
                providers.validate_profile(profile(**change))
        with self.assertRaises(providers.ConfigurationError):
            providers.ProviderRouter({**settings(), 'routes': {'text': ['invalid']}})

    def test_endpoint_constraints(self):
        for url in ['http://cloud.example/v1', 'https://a:secret@cloud.example/v1',
                    'https://cloud.example/v1?key=secret', 'https://cloud.example/v1#secret',
                    'https://cloud.example/%2e%2e/v1', 'https://127.0.0.1/v1', 'https://cloud.example/chat/completions']:
            with self.assertRaises(providers.ConfigurationError):
                providers.validate_profile(profile(endpoint=url))
        for url in ['http://192.168.50.20:8081/v1', 'http://localhost:8081/v1', 'https://example.com/v1']:
            with self.assertRaises(providers.ConfigurationError):
                providers.validate_profile(profile(locality='local', endpoint=url))
        self.assertEqual(providers.validate_profile(profile(locality='local', endpoint='http://[::1]:8081/v1/')).endpoint,
                         'http://[::1]:8081/v1')

    def test_openai_text_request_and_usage(self):
        router, fake = self.router()
        result = router.text('synthetic text', invocation_granted=True)
        self.assertEqual(result.status, 'succeeded_unverified')
        request = fake.requests[0]
        body = json.loads(request.body)
        self.assertTrue(request.url.endswith('/compatible-mode/v1/chat/completions'))
        self.assertEqual(request.headers['Authorization'], 'Bearer synthetic-secret-never-real')
        self.assertEqual(body['messages'][0]['content'], 'synthetic text')
        self.assertEqual(result.usage['totalTokens'], 5)
        self.assertEqual(result.provenance['validationLevel'], 'injected_transport')
        self.assertNotIn('synthetic-secret', repr(request))
        self.assertNotIn('synthetic-secret', json.dumps(result.to_dict()))

    def test_cloud_media_requires_separate_explicit_policy(self):
        router, fake = self.router()
        result = router.describe_image('synthetic', synthetic_image(), invocation_granted=True)
        self.assertEqual(result.error_code, 'cloud_media_upload_not_allowed')
        self.assertFalse(fake.requests)
        # Text remains a separately configured route; no hidden media upload.
        self.assertEqual(router.text('synthetic', invocation_granted=True).status, 'succeeded_unverified')

    def test_openai_vision_uses_same_validated_bytes_and_client_schema(self):
        router, fake = self.router(profile(upload=True), oa_response(json.dumps(visual_value())))
        image = synthetic_image()
        result = router.describe_image('synthetic', image, invocation_granted=True)
        self.assertEqual(result.status, 'succeeded_unverified')
        body = json.loads(fake.requests[0].body)
        encoded = body['messages'][0]['content'][1]['image_url']['url'].split(',', 1)[1]
        self.assertEqual(base64.b64decode(encoded), image.data)
        self.assertEqual(body['response_format'], {'type': 'json_object'})
        self.assertEqual(result.provenance['recipe']['image']['sha256'], providers.digest(image.data))
        self.assertEqual(result.provenance['recipe']['image']['visiblePixelPrivacy'], 'not_verified')

    def test_local_vision_does_not_need_cloud_upload_permission(self):
        router, fake = self.router(profile(locality='local'), oa_response(json.dumps(visual_value())))
        self.assertEqual(router.describe_image('synthetic', synthetic_image(), invocation_granted=True).status,
                         'succeeded_unverified')
        self.assertNotIn('Authorization', fake.requests[0].headers)

    def test_png_metadata_cannot_be_bypassed_by_redaction_claim(self):
        for kind in [b'eXIf', b'tEXt', b'iTXt', b'zTXt', b'iCCP']:
            image = replace(synthetic_image(png(png_chunk(kind, b'GPS=synthetic'))), redaction_id='claimed-redacted')
            with self.assertRaises(providers.InputError):
                image.validated_info()
        with self.assertRaises(providers.InputError):
            synthetic_image(png()+b'private trailing metadata').validated_info()
        with self.assertRaises(providers.InputError):
            synthetic_image(png(width=4096)).validated_info()

    def test_jpeg_rejects_exif_comments_and_thumbnails(self):
        self.assertEqual(synthetic_image(jpeg(), 'image/jpeg').validated_info()['width'], 1)
        for marker, payload in [(0xe1, b'Exif\x00\x00GPS'), (0xed, b'IPTC'), (0xfe, b'comment'),
                                (0xe0, b'JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x01\x01\x00\x00\x00')]:
            extra = b'\xff'+bytes([marker])+struct.pack('>H',len(payload)+2)+payload
            with self.assertRaises(providers.InputError):
                synthetic_image(jpeg(extra), 'image/jpeg').validated_info()

    def test_original_heic_urls_and_raw_bytes_are_not_accepted(self):
        router, fake = self.router(profile(upload=True))
        for image in [b'image', 'https://example.com/original.jpg', replace(synthetic_image(), mime_type='image/heic')]:
            self.assertEqual(router.describe_image('synthetic', image, invocation_granted=True).status, 'rejected')
        self.assertFalse(fake.requests)

    def test_gemini_text_and_vision_protocol(self):
        response = {'modelVersion': 'synthetic-gemini', 'candidates': [{'finishReason': 'STOP', 'content': {'parts': [
            {'thought': True, 'text': 'do not expose thought'}, {'text': json.dumps(visual_value())}]}}],
            'usageMetadata': {'promptTokenCount': 10, 'candidatesTokenCount': 4, 'totalTokenCount': 14}}
        router, fake = self.router(profile(adapter='gemini', upload=True), response)
        result = router.describe_image('synthetic', synthetic_image(), invocation_granted=True)
        self.assertEqual(result.status, 'succeeded_unverified')
        request = fake.requests[0]; body = json.loads(request.body)
        self.assertTrue(request.url.endswith('/v1beta/models/synthetic-model:generateContent'))
        self.assertNotIn('key=', request.url)
        self.assertEqual(request.headers['x-goog-api-key'], 'synthetic-secret-never-real')
        self.assertEqual(body['generationConfig']['responseJsonSchema'], providers.VISUAL_SCHEMA)
        self.assertEqual(body['contents'][0]['parts'][1]['inlineData']['mimeType'], 'image/png')
        self.assertEqual(result.usage['totalTokens'], 14)
        fake.response = {'candidates': [{'finishReason': 'STOP', 'content': {'parts': [{'text': 'plain'}]}}]}
        self.assertEqual(router.text('synthetic', invocation_granted=True).data, 'plain')

    def test_embeddings_preserve_input_order_and_validate_dimensions(self):
        response = {'data': [{'index': 1, 'embedding': [3., 4.]}, {'index': 0, 'embedding': [1., 2.]}]}
        router, fake = self.router(response=response)
        result = router.embed(['first', 'second'], dimensions=2, invocation_granted=True)
        self.assertEqual(result.data['vectors'], [[1., 2.], [3., 4.]])
        self.assertEqual(result.usage, {'status': 'not_reported'})
        self.assertTrue(fake.requests[0].url.endswith('/embeddings'))
        self.assertEqual(json.loads(fake.requests[0].body)['dimensions'], 2)
        fake.response = {'data': [{'index': 0, 'embedding': [1., 2.]}, {'index': 0, 'embedding': [3., 4.]}]}
        self.assertEqual(router.embed(['a', 'b'], invocation_granted=True).error_code, 'embedding_indices_invalid')

    def test_gemini_batch_embedding_protocol(self):
        router, fake = self.router(profile(adapter='gemini'), {'embeddings': [{'values': [1., 2.]}, {'values': [3., 4.]}]})
        result = router.embed(['first', 'second'], dimensions=2, invocation_granted=True)
        self.assertEqual(result.status, 'succeeded_unverified')
        body = json.loads(fake.requests[0].body)
        self.assertEqual(len(body['requests']), 2)
        self.assertEqual(body['requests'][0]['content']['parts'][0]['text'], 'first')
        self.assertEqual(body['requests'][0]['outputDimensionality'], 2)
        self.assertTrue(fake.requests[0].url.endswith(':batchEmbedContents'))

    def test_invalid_embeddings_and_nan_are_rejected(self):
        for vectors in [[[0, 0]], [[1, True]], [[float('nan'), 1]], [[1, 2], [1]]]:
            router, fake = self.router(response={'data': [{'index': i, 'embedding': v} for i, v in enumerate(vectors)]})
            self.assertEqual(router.embed(['x']*len(vectors), invocation_granted=True).status, 'failed')

    def test_schema_mismatch_truncation_and_safety_are_not_success(self):
        router, fake = self.router(profile(upload=True), oa_response('{"description":"missing required arrays"}'))
        self.assertEqual(router.describe_image('synthetic', synthetic_image(), invocation_granted=True).error_code,
                         'response_schema_mismatch')
        fake.response = oa_response('partial', finish='length')
        result = router.text('synthetic', invocation_granted=True)
        self.assertEqual(result.status, 'uncertain'); self.assertIsNone(result.data)
        fake.response = oa_response('', finish='content_filter')
        self.assertEqual(router.text('synthetic', invocation_granted=True).status, 'blocked')
        router, fake = self.router(profile(adapter='gemini'), {'promptFeedback': {'blockReason': 'SAFETY'}})
        self.assertEqual(router.text('synthetic', invocation_granted=True).status, 'blocked')

    def test_unsupported_schema_fails_before_request(self):
        router, fake = self.router()
        for schema in [{'type': 'object', '$ref': 'private'}, {'type': 'string', 'minLength': 'bad'}, {'type': ['string', 'null']}]:
            self.assertEqual(router.text('synthetic', json_schema=schema, invocation_granted=True).status, 'rejected')
        self.assertFalse(fake.requests)

    def test_errors_cannot_echo_provider_body_key_or_headers(self):
        router, fake = self.router(response=b'synthetic-secret-never-real Authorization: do not echo', status=401)
        result = router.text('synthetic', invocation_granted=True)
        self.assertEqual(result.error_code, 'http_error')
        self.assertNotIn('synthetic-secret', json.dumps(result.to_dict()))
        fake.error = RuntimeError('synthetic-secret-never-real in transport exception')
        self.assertEqual(router.text('synthetic', invocation_granted=True).error_code, 'transport_failure')
        self.assertNotIn('synthetic-secret', json.dumps(router.text('synthetic', invocation_granted=True).to_dict()))

    def test_missing_credentials_and_no_fallback(self):
        router, fake = self.router(environment={})
        self.assertEqual(router.text('synthetic', invocation_granted=True).error_code, 'credential_environment_missing_or_invalid')
        self.assertFalse(fake.requests)
        router, fake = self.router(status=429)
        self.assertEqual(router.text('synthetic', invocation_granted=True).http_status, 429)
        self.assertEqual(len(fake.requests), 1)

    def test_request_recipe_changes_with_model_prompt_and_schema(self):
        router, fake = self.router()
        first = router.text('one', invocation_granted=True).provenance['requestRecipe']
        self.assertNotEqual(first, router.text('two', invocation_granted=True).provenance['requestRecipe'])
        other, _ = self.router(profile(model='another-model'))
        self.assertNotEqual(first, other.text('one', invocation_granted=True).provenance['requestRecipe'])
        fake.response = oa_response('{"value":"ok"}')
        schema = {'type': 'object', 'properties': {'value': {'type': 'string'}}, 'required': ['value']}
        self.assertNotEqual(first, router.text('one', json_schema=schema, invocation_granted=True).provenance['requestRecipe'])

    def test_http_transport_disables_ambient_proxy_and_redirect(self):
        captured = []
        class Response:
            status = 200
            def __enter__(self): return self
            def __exit__(self, *args): return False
            def read(self, limit): return b'{}'
        class Opener:
            def open(self, request, timeout): return Response()
        def build(*handlers):
            captured.extend(handlers); return Opener()
        with patch('urllib.request.build_opener', side_effect=build):
            result = providers.HTTPTransport().send(providers.TransportRequest('http://127.0.0.1/v1/test', {}, b'{}'))
        self.assertEqual(result.status, 200)
        proxy = next(h for h in captured if isinstance(h, urllib.request.ProxyHandler))
        self.assertEqual(proxy.proxies, {})
        handler = next(h for h in captured if isinstance(h, providers._NoRedirect))
        with self.assertRaises(urllib.error.HTTPError):
            handler.redirect_request(urllib.request.Request('https://example.com'), None, 302, 'redirect', {}, 'https://elsewhere.invalid')


if __name__ == '__main__':
    unittest.main()
