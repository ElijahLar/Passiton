# Patch 02 – order och administration

## Driftsättning

Utgå från Patch 01 på feature/verification-disputes-controls. Prova först i ett Supabase-testprojekt med samtliga tidigare migreringar. Kör hela `backend/supabase/migrations/202611260001_orders_admin.sql` i SQL Editor som projektägare. Publicera sedan frontend från samma revision och ladda om öppna flikar. Samordna dessa två steg. En gammal frontend som finns kvar under bytet kan inte längre skapa demoorder eller läsa det gamla dispytgränssnittets råtabeller.

Migreringen bevarar historiska poster och märker alla befintliga annonser som vanliga annonser. Den upphäver klienternas åtkomst till tre gamla köp-RPC:er. Privat orderdata och betalningshistorik har RLS och läses via behörighetskontrollerade funktioner. Befintliga demoorder och deras meddelanden hör fortsatt ihop och kan öppnas under Order och dispyter. Den gamla webbläsarhistoriken importeras inte eftersom den saknar säker kontokoppling.

Kontrollera att Supabase Cron visar jobbet `passiton-order-expiry` och en lyckad körning. Det städar reservationer och utgångna prisförslag varje minut. Kontrollera även leveransen av ett verifierat testkontos köpnotis via den befintliga Resend-funktionen. Inga nya API-nycklar behövs.

## Prova genom webbplatsen

1. Logga in som admin. Öppna **Mitt PassItOn → Administration → Användare**. Sök fram ett separat testkonto som ska vara säljare. Välj **Skapa syntetiskt testkort åt kontot** och ange en motivering. Upprepa för att prova en varukorg med flera rader. Testkorten innehåller varken presentkortskod eller PIN.
2. Öppna marknaden som en annan användare och välj ett **PassItOn Testkort**. Lägg ett eller flera i varukorgen. **Reservera testkort** visar den serverberäknade summan och sista betalningstid. **Bekräfta testbetalning** kör valt testresultat.
3. Prova godkänd, nekad, avbruten och tekniskt fel. Vid tekniskt fel kan samma beställning återupptas från kassan eller historiken. Vid godkänd testbetalning ska ordernumret vara detsamma i bekräftelsen och historiken på en annan enhet. Säljaren ser sina rader och en anonym köparreferens.
4. Prova ett accepterat prisförslag. Priset hämtas från budet. En vanlig reservation gäller normalt 15 minuter. Ett accepterat bud har kvar sin separata 24-timmarsfrist efter en avbruten checkout. Admin kan ändra tidsgränsen för nya checkoutreservationer i Översikt.
5. Sök efter ordernumret i administrationen. Öppna betalningen, lägg till en intern anteckning och återbetala testordern. Kontrollera notiser, orderhändelser och adminlogg. En återbetalning återpublicerar inte det köpta testkortet.
6. Öppna Annonsgranskning och kontrollera att fotobevis, saldo och företagsregister från Patch 01 går att hantera. Öppna en befintlig dispyt från Dispyter och prova meddelande, privat bildbevis och simulerat beslut enligt befintliga regler. Köpare och säljare har fortsatt tillgång via sin personliga vy.
7. Begränsa testköp för ett konto och prova ett köp därifrån. Häv begränsningen med motivering. Öppna ett riskärende och avsluta det. Logga sedan ut och öppna samma webbläsare som en annan användare. Kontrollera historik, orderbekräftelse och adminåtkomst.

## Tester

Kör `node --test tests/*.test.cjs`. Kör `tests/orders-admin.sql` i SQL Editor på en migrerad testdatabas. Testet använder syntetiska konton, skapar order, testar nekade åtgärder, rollback vid blandad varukorg, accepterat bud, isolerade säljarvyer, återbetalning, gamla dispyter och API-behörigheter. Hela testet rullas tillbaka.

För en kapplöpning mellan två PostgreSQL-sessioner finns `bash tests/order-concurrency.sh`. Det kräver psql, TEST_DATABASE_URL och UUID:n för ett tillgängligt syntetiskt TEST_CARD och två distinkta TEST_BUYER_A och TEST_BUYER_B. Använd ett testprojekt. Den vinnande testordern avbryts efter kontrollen och finns kvar i testhistoriken.

## Struktur och gränser

- Databasfunktionerna start_checkout, mock_checkout och order_detail skapar en gemensam beställning med låsta orderrader, betalningsreferens, belopp, fem procents säljaravgift, reservationer och händelser. Checkouten binder en idempotensnyckel till köpare och sorterad varukorg. Den privata reservationsraden är unik per aktivt kort.
- Frontendfilerna app.js, order-center.js och dashboard-hub.js hanterar kassa, kontohistorik och administration. disputes.js och notifications.js kopplar befintliga ärenden och notiser till rätt vy. CSS och HTML finns i dashboard-hub.css och index.html.
- Mockbetalningar och simulerade återbetalningar kan aldrig lämna ut koder, skapa riktiga säljarutbetalningar eller starta en kontrollperiod. Orderrader har separata leveransstatusar och kan kopplas till en framtida slutkontroll. Identitetsfunktionen visar ”Verifiering ej ansluten” tills verifieringsintegrationen finns.
- Köpar- och säljarnotiser använder befintlig Resend-kö och inställningen för köp. Administrativa granskningsnotiser är interna. Databasens pg_cron-schemaläggning och riktiga mejlleveranser behöver verifieras i det hostade testprojektet.

## PR-text

Lägger till backendbaserade beställningar, reservationer och simulerad betalning för syntetiska testkort. Köp och försäljningar visas på kontot. Administrationen samlar order, dispyter, annonsgranskning, användare, riskärenden och betalningar. Kör order- och adminmigreringen före frontend.
