import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

import 'models.dart';

final _p256 = ECDomainParameters('prime256v1');
final _signaturePattern = RegExp(r'^[0-9a-f]{128}$');

class DeviceKey {
  DeviceKey._(this._key)
    : wire = base64Url.encode(_key.Q!.getEncoded(true)),
      fingerprint = sha256.convert(_key.Q!.getEncoded(false)).toString();

  factory DeviceKey.fromWire(String wire) {
    final bytes = readBase64(wire, 33);
    if (bytes.first != 2 && bytes.first != 3) {
      throw const FormatException('设备公钥格式无效');
    }
    try {
      final point = _p256.curve.decodePoint(bytes)!;
      final key = DeviceKey._(ECPublicKey(point, _p256));
      if (key.wire == wire) return key;
    } on ArgumentError {
      // Invalid compressed point.
    }
    throw const FormatException('设备公钥格式无效');
  }

  factory DeviceKey.fromCertificate(String pem) {
    try {
      final info = X509Utils.x509CertificateFromPem(
        pem,
      ).tbsCertificate!.subjectPublicKeyInfo;
      if (info.algorithm != '1.2.840.10045.2.1' ||
          info.parameter != '1.2.840.10045.3.1.7') {
        throw const FormatException('不支持的 TLS 设备证书');
      }
      final der = Uint8List.fromList(
        StringUtils.chunk(
          info.bytes!,
          2,
        ).map((octet) => int.parse(octet, radix: 16)).toList(),
      );
      final key = CryptoUtils.ecPublicKeyFromDerBytes(der, parameters: _p256);
      return DeviceKey.fromWire(base64Url.encode(key.Q!.getEncoded(true)));
    } on Object {
      throw const FormatException('TLS 设备证书无法读取');
    }
  }

  final ECPublicKey _key;
  final String wire;
  final String fingerprint;

  bool verify(Uint8List transcript, String signature) {
    if (!_signaturePattern.hasMatch(signature)) return false;
    final signer = ECDSASigner(SHA256Digest())
      ..init(false, PublicKeyParameter(_key));
    return signer.verifySignature(
      transcript,
      ECSignature(
        BigInt.parse(signature.substring(0, 64), radix: 16),
        BigInt.parse(signature.substring(64), radix: 16),
      ),
    );
  }
}

class DeviceIdentity {
  DeviceIdentity.fromPem(this.certificate, this.privateKeyPem)
    : key = DeviceKey.fromCertificate(certificate),
      _privateKey = CryptoUtils.ecPrivateKeyFromPem(privateKeyPem),
      certificateHash = sha256
          .convert(CryptoUtils.getBytesFromPEMString(certificate))
          .toString();

  factory DeviceIdentity.generate() {
    final pair = CryptoUtils.generateEcKeyPair();
    final privateKey = pair.privateKey as ECPrivateKey;
    final publicKey = pair.publicKey as ECPublicKey;
    final csr = X509Utils.generateEccCsrPem(
      {'CN': 'Zero Local Transfer'},
      privateKey,
      publicKey,
    );
    final serial = BigInt.parse(newJobId(), radix: 16) + BigInt.one;
    final cert = X509Utils.generateSelfSignedCertificate(
      privateKey,
      csr,
      3650,
      serialNumber: serial.toString(),
      notBefore: DateTime.now().toUtc().subtract(const Duration(days: 1)),
      cA: false,
      extKeyUsage: [ExtendedKeyUsage.SERVER_AUTH],
    );
    return DeviceIdentity.fromPem(
      cert,
      CryptoUtils.encodeEcPrivateKeyToPem(privateKey),
    );
  }

  final String certificate;
  final String privateKeyPem;
  final DeviceKey key;
  final ECPrivateKey _privateKey;
  final String certificateHash;

  SecurityContext serverContext(String applicationProtocol) => tlsContext()
    ..setAlpnProtocols([applicationProtocol], true)
    ..useCertificateChainBytes(ascii.encode(certificate))
    ..usePrivateKeyBytes(ascii.encode(privateKeyPem));

  String sign(Uint8List transcript) {
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter(_privateKey));
    final signature = signer.generateSignature(transcript) as ECSignature;
    final r = signature.r.toRadixString(16).padLeft(64, '0');
    final s = signature.s.toRadixString(16).padLeft(64, '0');
    return '$r$s';
  }
}

SecurityContext tlsContext() =>
    SecurityContext()..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;

Uint8List readBase64(String value, int length) {
  if (value.length != ((length + 2) ~/ 3) * 4) {
    throw const FormatException('协议字段长度无效');
  }
  final bytes = base64Url.decode(value);
  if (bytes.length != length || base64Url.encode(bytes) != value) {
    throw const FormatException('协议字段格式无效');
  }
  return bytes;
}
