# Bot de mise à jour des dépendances

Chaque jour, le workflow `.github/workflows/deps-updates.yml` recalcule depuis `develop`
toutes les mises à jour npm autorisées par les plages de `app/package.json` (patch et minor,
failles comprises). Il pousse le résultat sur la branche fixe `deps/daily` et ouvre, met à
jour ou ferme **une seule PR**.

- Seul `app/package-lock.json` change. Les plages de `package.json` ne sont jamais élargies :
  une montée de majeure reste manuelle (raison « contrainte » dans la PR).
- **Maturité** : seules les versions publiées depuis au moins 3 jours sont retenues
  (`MATURITY_DAYS`). Une advisory dont le correctif est plus récent apparaît « maturite »
  dans la PR, puis est corrigée automatiquement quelques jours plus tard.
- Aucun changement → la branche `deps/daily` est supprimée et la PR périmée fermée.
- Le moindre échec d'outil rend le run rouge, et aucune PR partielle n'est publiée.

Le script de mise à jour est `.ci/deps-bot.sh`. On peut le lancer en local :

```bash
docker run --rm -v "$PWD":/w -w /w -e DEPS_BOT_OUT=/tmp/out node:26-slim bash -c '
  apt-get update -qq && apt-get install -y -qq jq git
  git config --global --add safe.directory /w
  .ci/deps-bot.sh npm && .ci/deps-bot.sh report'
git checkout app/package-lock.json   # annule le test
```

## Installation (une seule fois)

1. **GitHub App** : ajouter `Doxer-JS` à l'installation de l'App `romainmillan-security-bot`
   (réglages de l'installation → *Only select repositories*). Ne pas créer d'autre App.
2. **Secrets** du dépôt (*Settings → Secrets and variables → Actions*) :
   `SECURITY_BOT_CLIENT_ID` et `SECURITY_BOT_PRIVATE_KEY`, avec les mêmes valeurs que dans
   les autres dépôts. Le jeton d'App est indispensable. Une PR créée avec `GITHUB_TOKEN` ne
   déclencherait pas la CI (`ci.yml`).
3. **Label** `dependencies` : `gh label create dependencies --color 0366d6`.
4. **Dependabot** : garder les *alerts*, ne **pas** activer les *security updates* (sinon
   une PR par paquet en doublon de celle du bot).
5. Fusionner le workflow sur `develop` : le planning n'est lu que sur la branche par défaut.

## Exploitation

- **Relance manuelle** : `gh workflow run deps-updates.yml`, ou *Actions → Deps updates →
  Run workflow*.
- **Refuser une mise à jour** : ajouter le paquet à `.github/deps-ignore.txt`, avec une raison
  obligatoire après `#`. Sinon la PR fermée revient le lendemain.
- **Planning** : `23 4 * * *` UTC (≈ 5 h 23 à Paris en hiver). Le cron GitHub n'est pas
  garanti : il peut être retardé, voire sauté. Sur un dépôt public, GitHub le **désactive
  après 60 jours sans activité** : le réactiver depuis l'onglet Actions le cas échéant.
- **Audit de CI** : `npm audit --audit-level=high` est bloquant sur les PR et seulement
  indicatif sur les push. Pendant le délai de maturité, la PR du bot peut donc être rouge à
  l'audit. En cas de faille grave, faire la mise à jour à la main sans attendre.

## Limites assumées (niveau simple)

- `npm update` tourne dans le job qui reçoit ensuite le jeton d'écriture. L'option
  `--ignore-scripts` empêche l'exécution des scripts d'installation. Le script vérifie que
  chaque `resolved` pointe sur `registry.npmjs.org` et que chaque entrée a une `integrity`.
  Il ne compare pas le patch aux métadonnées du registre (c'est ce qu'apporte le niveau
  durci).
- Sans protection de branche, le jeton de l'App peut techniquement pousser sur `develop`.
- Aucun signal de vie : si les runs échouent sans que personne ne regarde, il n'y a
  simplement plus de PR.
