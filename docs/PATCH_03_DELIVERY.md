# Patch 03 – slutkontroll, kodleverans och dispyter

## Installation
1. Säkerställ att Patch 02:s migration 202611300002_order_paypal.sql är installerad.
2. Kör hela backend/supabase/migrations/202612040001_order_delivery.sql i Supabase SQL Editor. Kör inte äldre migrationer igen.
3. Deploya paypal-orders från backend: `cd backend && npx supabase functions deploy paypal-orders --project-ref wcitckdgzjncglwymeks --no-verify-jwt`.
4. Starta frontend från repots rot: `python3 -m http.server 8000`, öppna http://localhost:8000/frontend/. Den lokala granskningsservern på `http://localhost:8765` stöds också efter deployment av `paypal-orders`.
5. Kontrollera cronjobbet passiton-delivery-settlement. Befintlig Resend-funktion och mejlpreferenser återanvänds.

## Prova
Använd tre separata konton (köpare, säljare, admin) och ett presentkort som är avsett för test. Genomför en PayPal Sandbox-betalning. Öppna Mitt PassItOn → Administration → Slutkontroll. Visa kortuppgifterna och kontrollera saldo/giltighet hos företaget. Godkänn. Köparen öppnar Mitt PassItOn → Order och dispyter; koden visas endast efter separat behörighetskontrollerad begäran. Kontrollera nedräkning, godkänn eller öppna en dispyt. Säljaren svarar och båda kan bifoga privata bilder. Efter säljarens svar eller 24 timmar kan parterna eskalera. Admin hanterar ärendet under Administration → Dispyter. Utbetalning är simulerad.

## Avgränsningar
- Ingen riktig säljarutbetalning. Sandbox är inte ett escrow-system. Använd aldrig ett värdefullt riktigt presentkort i detta testflöde.
- Helåterbetalning finns för enskilt kort eller hela ordern när alla kort kräver återbetalning. Befintlig manuell helåterbetalning före leverans finns kvar. Vid blandad order väntar felaktig rad på framtida delåterbetalning. Ingen falsk återbetalningsbekräftelse.
- Admin kan läsa/skriva i en eskalerad dispyt, men inte före eskalering. Äldre demoärenden finns kvar.
- Bildbevis får inte innehålla identifierande uppgifter eller koder; uppladdaren måste maskera dem själv. Inga användar-ID:n i nya bildsökvägar.
- Slutkontrollen är manuell; ingen automatiserad kontroll hos företag.
- SQL-testet körs separat i en migrerad testdatabas och rullar tillbaka. Live Supabase, PayPal och Resend måste verifieras separat.
