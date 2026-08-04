# GlobalSwipe — Beslutningsprincipper for Claude Code

Denne fil læses automatisk ved sessionstart. Brug principperne herunder til
selv at løse konflikter, der matcher mønstrene — spørg KUN, hvis en konflikt
ikke matcher noget herunder, eller hvis den involverer pengebevægelse,
sikkerhed, eller autentificering (se "Kræver altid godkendelse" nederst).

## Grundregel: 001 er sandheden, 002 er mistænkt

`001_ledger.sql` er testet, kørt, og verificeret empirisk flere gange.
`002_ledger_enterprise.sql` blev skrevet som en "enterprise-skala"-udvidelse,
men blev ALDRIG kørt eller testet, før denne gennemgang. Hvor de to er
uenige, antag som udgangspunkt, at 001 har ret, og 002 skal rettes til at
matche — ikke omvendt. Dette mønster gentog sig konsekvent gennem hele
gennemgangen.

## Konkrete, allerede besluttede regler

1. **Tabelkonflikter (CREATE TABLE genopretter noget 001 allerede har):**
   Gør 002's version betinget/ALTER-baseret. Tilføj nye kolonner via
   `ALTER TABLE ... ADD COLUMN IF NOT EXISTS`, genopret aldrig en
   eksisterende tabel.

2. **Partitionering:** Fjern den, medmindre der er en konkret, dokumenteret
   grund til at bevare den NU (ikke "kan blive nødvendig ved 100M+ rækker
   engang"). Bevar altid fremmednøgler og primærnøgler frem for at ofre dem
   for at bevare partitionering, appen ikke har brug for endnu.

3. **Datatype-fejl (fx forkert cast):** Ret til den korrekte, specifikke
   Postgres-type — brug ikke en bredere/upræcis type (som `bigint` i stedet
   for `xid8`), bare fordi den også "virker."

4. **Fortegns-/værdi-CHECK-constraints, der modsiger dokumenteret hensigt
   andre steder i kodebasen (kommentarer i 001, designbeslutninger tidligere
   i projektet):** Ret constraint'en til at matche den dokumenterede hensigt.
   Ret ALDRIG seed-data eller testdata for at få dem til at passe til en
   forkert regel — det kan stille ændre betydningen af en transaktion.

5. **`assert_balanced()`-triggeren (fra 001) er DEN reelle
   integritetsgaranti** for double-entry-bogføring. Yderligere per-postering-
   constraints (som et fortegns-tjek per linje) er typisk overflødige og
   ofte forkerte — en konto ophober sit fortegn over tid, hver enkelt
   postering behøver ikke have et fast fortegn.

6. **Selvtests/smoke-tests indlejret i en migrationsfil:** Fjern kaldet fra
   migrationens automatiske kørsel. En migration skal kun ændre skemaet.
   Funktionen må gerne forblive defineret til manuel brug. Reelt testansvar
   ligger i `integration_test_v31.sql`, ikke i migrationsfilerne selv.

7. **Meningsfulde forretningsgrænser (fx minimumssaldo på en float-konto
   som `partner_prefund`):** Fjern IKKE grænsen — den er der med vilje, ikke
   ved en fejl. Juster i stedet værdien, så den passer til nuværende skala.
   Skeln dette fra rene tekniske demo-artefakter, som trygt kan fjernes.

## Push-disciplin

Commit og push efter HVER verificeret, isoleret ændring — ikke først når alt
er "færdigt." Lokalt arbejde, der aldrig pushes, kan gå tabt, hvis
sessionen/containeren genstartes (det er allerede sket én gang i dette
projekt).

## Kræver ALTID eksplicit godkendelse, uanset hvor oplagt løsningen virker

- Alt, der ændrer, hvordan penge bevæger sig, eller hvilken konto der
  krediteres/debiteres
- Alt i autentificering/autorisation (hvor `customerId`/`userId` kommer fra)
- Nye hemmeligheder, tokens, eller adgangsnøgler — disse må ALDRIG stå i en
  fil eller besked, kun i miljøvariabler/secrets
- Enhver ændring, der fjerner en sikkerhedskontrol (RLS, foreign keys,
  append-only-triggere), selv midlertidigt
