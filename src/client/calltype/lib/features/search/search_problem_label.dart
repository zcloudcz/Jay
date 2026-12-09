import 'package:calltype_core/search/search_query.dart';

import '../../l10n/l10n.dart';

String searchProblemLabel(AppLocalizations l, SearchProblemKind problem) =>
    switch (problem) {
      SearchProblemKind.emptyValue => l.searchFilterValue,
      SearchProblemKind.badDate => l.searchBadDate,
      SearchProblemKind.unknownHas => l.searchBadHas,
      SearchProblemKind.badScope ||
      SearchProblemKind.unresolvedScope => l.searchBadScope,
      SearchProblemKind.unresolvedSender => l.searchBadSender,
      SearchProblemKind.unresolvedBot => l.searchBadBot,
      SearchProblemKind.badQuestion => l.searchBadQuestion,
    };
