import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/snippet_service.dart';

void main() {
  group('CommandSnippet tests', () {
    test('extracts parameter placeholders', () {
      final snippet = CommandSnippet(
        id: 'test',
        title: 'Test',
        template: 'docker compose logs -f {{service}} --tail={{lines}}',
        description: 'Test description',
        category: 'Test',
      );

      expect(snippet.parameters, containsAll(['service', 'lines']));
    });

    test('interpolates parameters correctly', () {
      final snippet = CommandSnippet(
        id: 'test',
        title: 'Test',
        template: 'curl -H "Auth: {{token}}" {{url}}',
        description: 'Test curl',
        category: 'Test',
      );

      final rendered = snippet.interpolate({
        'token': 'secret123',
        'url': 'https://api.example.com',
      });

      expect(rendered, equals('curl -H "Auth: secret123" https://api.example.com'));
    });

    test('loads default snippets cleanly', () {
      final snippets = SnippetService.loadAll();
      expect(snippets.isNotEmpty, isTrue);
      expect(snippets.any((s) => s.id == 'docker-ps'), isTrue);
    });
  });
}
