import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:error_reports_manager/error_reports_manager.dart';
import 'package:test/test.dart';

// הוקטורים נגזרו מהקוד של אוצריא עצמה, לא נכתבו ביד:
// - `digest_fixtures.json` הועתק כמות שהוא מ-`test/fixtures/text_corrections/`
//   באוצריא (upstream/dev, 52678edb395ff04c98b6cb7adf187086bda5f532) — אותו
//   קובץ שהאתר בודק מולו.
// - `api_payload_golden.json` הופק באותו commit: `DirectErrorReport.fromJson`
//   על כל `stored`, ואז `toApiPayload()` ו-`contentDigest` של אוצריא.
Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('test/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;

void main() {
  test('schema 2 matches the current Dart contract shared with the server', () {
    final fixture = _fixture('app_report_schema2.json');
    final original =
        AppReport.fromJson(Map<String, dynamic>.from(fixture['stored'] as Map));
    final report =
        AppReport.fromJson(original.toJson()).copyWith(product: null);
    expect(report.validate(), isNull);
    expect(report.toApiPayload(), fixture['payload']);
    expect(report.otherAttachmentBytes + report.images.single.bytes.length,
        fixture['attachmentBytes']);
  });

  test('schema 2 preserves full diagnostics/log at 10/20 MiB byte boundaries',
      () {
    const limit = 10 * 1024 * 1024;
    final original = AppReport.fromJson(Map<String, dynamic>.from(
        _fixture('app_report_schema2.json')['stored'] as Map));
    final diagnostics = {'blob': 'x' * (limit - 11)};
    final log = String.fromCharCode(0) * limit;
    final report = original.copyWith(
      diagnostics: diagnostics,
      errorLog: log,
      images: [],
      minidump: null,
    );
    expect(report.validate(), isNull);
    expect(report.otherAttachmentBytes, 2 * limit);
    expect(report.toApiPayload()['attachments'], {
      'diagnostics': diagnostics,
      'errorLog': log,
    });
    expect(utf8.encode(jsonEncode(report.toApiPayload())).length,
        lessThanOrEqualTo(AppReport.maxRequestBytes));
    expect(report.copyWith(errorLog: '${log}x').validate(),
        'attachments.errorLog');
    expect(
        report.copyWith(
            diagnostics: {'blob': '${diagnostics['blob']}x'}).validate(),
        'attachments.diagnostics');
  });

  group('דיווחי תוכנה ותוספים מול המודלים המקוריים של אוצריא', () {
    final golden = _fixture('other_reports_golden.json');
    test('המקור מתועד', () {
      expect(golden['source'],
          contains('ab9ec8b7a73bab85c46ae3610269f29616b0cae0'));
    });
    for (final c in (golden['cases'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'] as String, () {
        final stored = Map<String, dynamic>.from(c['stored'] as Map);
        if (c['expandLargeFields'] == true) {
          stored.addAll({
            'title': '${'a' * 199}😀truncated',
            'diagnostics': {'huge': 'א' * 160000},
            'errorLog': 'א😀' * 50000,
            'images': [],
          });
        }
        final Map<String, dynamic> body;
        if (c['kind'] == 'app') {
          final report = AppReport.fromJson(stored);
          expect(report.validate() == null, c['valid']);
          body = report.toApiPayload();
        } else {
          body = PluginReportRecord.fromJson(stored).toApiPayload();
        }
        if (c['payloadSha256'] != null) {
          expect(sha256.convert(utf8.encode(jsonEncode(body))).toString(),
              c['payloadSha256']);
        } else {
          expect(jsonDecode(jsonEncode(body)), c['payload']);
        }
      });
    }
  });

  group('OCJ-1 מול ה-fixtures של אוצריא והאתר', () {
    final cases =
        (_fixture('digest_fixtures.json')['cases'] as List).cast<Map>();

    test('יש מה לבדוק', () => expect(cases, isNotEmpty));

    for (final c in cases) {
      test('${c['name']}', () {
        expect(canonicalJsonEncode(c['input']), c['canonical']);
        expect(canonicalJsonSha256(c['input']), c['sha256']);
      });
    }

    test('surrogate בודד נדחה, זוג תקין נשמר', () {
      expect(canonicalJsonEncode('😀'), '"😀"');
      expect(() => canonicalJsonEncode('\uD83D'), throwsArgumentError);
    });
  });

  group('toApiPayload זהה לזה של אוצריא', () {
    final golden = _fixture('api_payload_golden.json');
    final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();

    test('המקור מתועד', () {
      expect(golden['source'], contains('52678edb395ff04c98b6cb7adf187086'));
      expect(cases.length, greaterThanOrEqualTo(7));
    });

    for (final c in cases) {
      test('${c['name']}', () {
        final stored = jsonDecode(jsonEncode(c['stored']));
        final report =
            DirectErrorReport.fromJson(stored as Map<String, dynamic>);
        expect(report.isSendable, c['sendable']);
        if (c['payload'] != null) {
          // דרך jsonEncode, כמו על החוט.
          expect(jsonDecode(report.apiBody), c['payload']);
        }
      });
    }
  });

  group('הצעת קישור זהה לזו של חוזה הדיווחים של אוצריא', () {
    final golden = _fixture('link_target_golden.json');
    final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();

    test('המקור מתועד', () {
      expect(golden['source'], contains('otzaria_report_contract'));
      expect(cases.length, 3);
    });

    for (final c in cases) {
      test('${c['name']}', () {
        final report = DirectErrorReport.fromJson(
            jsonDecode(jsonEncode(c['stored'])) as Map<String, dynamic>);
        expect(report.isLinkTarget, isTrue);
        expect(report.isSendable, isTrue);
        expect(report.contentDigest, c['contentDigest']);
        expect(jsonDecode(report.apiBody), c['payload']);
      });
    }

    Map<String, dynamic> stored() =>
        jsonDecode(jsonEncode(cases.first['stored'] as Map<String, dynamic>))
            as Map<String, dynamic>;

    test('הצעה ללא linkTarget, או שדה לא מוכר בהקשר — נדחית', () {
      final noTarget = stored()..remove('linkTarget');
      expect(() => DirectErrorReport.fromJson(noTarget), throwsArgumentError);
      final extra = stored();
      ((extra['linkTarget'] as Map)['link_context'] as Map)['x'] = 1;
      expect(() => DirectErrorReport.fromJson(extra), throwsArgumentError);
    });

    test('סוג דיווח לא מוכר אינו הופך לטקסט חופשי', () {
      final unknown = stored()..['reportKind'] = 'future_kind';
      expect(() => DirectErrorReport.fromJson(unknown), throwsArgumentError);
    });

    test('הצעה ב-schema 1, או לצד correction — נדחית', () {
      expect(() => DirectErrorReport.fromJson(stored()..['schemaVersion'] = 1),
          throwsArgumentError);
      expect(
          () => DirectErrorReport.fromJson(
              stored()..['correction'] = {'originalLine': 'x'}),
          throwsArgumentError);
    });

    test('הצעה עם surrogate בודד אינה ניתנת לשליחה', () {
      final bad = stored();
      (bad['linkTarget'] as Map)['proposed_target'] = '\uD83D';
      expect(() => DirectErrorReport.fromJson(bad), throwsArgumentError);
    });
  });

  group('סוג הבעיה בקישור (link_problem)', () {
    final cases = (_fixture('link_problem_golden.json')['cases'] as List)
        .cast<Map<String, dynamic>>();
    final base = (_fixture('link_target_golden.json')['cases'] as List)
        .first['stored'] as Map<String, dynamic>;

    Map<String, dynamic> storedFor(Map<String, dynamic> payload) {
      final location = payload['location'] as Map;
      final client = payload['client'] as Map;
      return jsonDecode(jsonEncode({
        ...base,
        'id': payload['report_id'],
        'senderEmail': payload['sender_email'],
        'subject': payload['subject'],
        'bookTitle': payload['book_title'],
        'currentRef': payload['current_ref'],
        'lineNumber': payload['line_number'],
        'selectedText': payload['selected_text'],
        'errorDetails': payload['error_details'],
        'contextText': payload['context_text'],
        'filePath': payload['file_path'],
        'sourceFolder': payload['source_folder'],
        'libraryVersion': payload['library_version'],
        'createdAt': payload['created_at'],
        'location': {
          'lineIndex': location['line_index'],
          'bookId': location['book_id'],
          'libraryBuildId': location['library_build_id'],
          'heRef': location['he_ref'],
        },
        'client': {
          'appVersion': client['app_version'],
          'platform': client['platform'],
        },
        'linkTarget': {
          'link_context': payload['link_context'],
          'link_problem': payload['link_problem'],
          if (payload.containsKey('proposed_target'))
            'proposed_target': payload['proposed_target'],
        },
      })) as Map<String, dynamic>;
    }

    for (final c in cases) {
      final payload = c['payload'] as Map<String, dynamic>;
      test('${c['name']} — גוף וחתימה כמו באוצריא', () {
        final report = DirectErrorReport.fromJson(storedFor(payload));
        expect(report.isSendable, isTrue);
        expect(report.contentDigest, c['sha256']);
        expect(jsonDecode(report.apiBody), payload);
      });
    }

    Map<String, dynamic> withLink(Map<String, dynamic> changes) {
      final stored = jsonDecode(jsonEncode(base)) as Map<String, dynamic>;
      (stored['linkTarget'] as Map).addAll(changes);
      return stored;
    }

    test('תיקיית המקור של ספר היעד נשמרת בחוזה ובגוף הדיווח', () {
      final stored = withLink({});
      final context = (stored['linkTarget'] as Map)['link_context'] as Map;
      (context['targetBook'] as Map)['sourceFolder'] = 'sefaria';
      final report = DirectErrorReport.fromJson(stored);
      expect(
        report.toApiPayload()['link_context']['targetBook']['sourceFolder'],
        'sefaria',
      );
    });

    test('target מפורש זהה לדיווח בלי השדה', () {
      final explicit =
          DirectErrorReport.fromJson(withLink({'link_problem': 'target'}));
      expect(explicit.apiBody, DirectErrorReport.fromJson(base).apiBody);
    });

    test('יעד חסר מותר רק כשהסוג אינו target, וסוג לא מוכר נדחה', () {
      for (final bad in <Map<String, dynamic>>[
        {'proposed_target': null},
        {'proposed_target': ' '},
        {'link_problem': 'future'},
        {'link_problem': 7},
        {'link_problem': 'not_a_link', 'proposed_target': 'א' * 2001},
      ]) {
        expect(() => DirectErrorReport.fromJson(withLink(bad)),
            throwsArgumentError,
            reason: '${bad.keys}');
      }
    });
  });

  group('isSendable', () {
    Map<String, dynamic> base() => {
          'id': 'x',
          'senderEmail': '',
          'subject': 's',
          'bookTitle': 'b',
          'currentRef': 'r',
          'lineNumber': 1,
          'createdAt': '2026-09-01T00:00:00.000Z',
          'schemaVersion': 2,
        };

    test('גוף מעל 256KB אינו נשלח', () {
      final report = DirectErrorReport.fromJson({
        ...base(),
        'contextText': 'א' * (DirectErrorReport.maxApiBodyBytes)
      });
      expect(report.isSendable, isFalse);
    });

    test('סכמה חדשה מהמוכרת אינה נשלחת', () {
      final report =
          DirectErrorReport.fromJson({...base(), 'schemaVersion': 3});
      expect(report.isSendable, isFalse);
    });

    test('שדה חובה חסר — fromJson זורק, כמו באוצריא', () {
      expect(
          () => DirectErrorReport.fromJson({...base()}..remove('lineNumber')),
          throwsA(anything));
    });
  });
}
