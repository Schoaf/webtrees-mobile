# webtrees-mobile

Android & iOS app for [webtrees](https://webtrees.net) sites, developed with Flutter. It needs the [api4webtrees](https://github.com/thobgg/api4webtrees) module on the server.

<a href="https://apps.apple.com/app/id6815108154"><img src="docs/app-store-badge.svg" height="40" alt="Download on the App Store"></a>
<a href="https://play.google.com/store/apps/details?id=net.webtrees.webtreesmobile"><img src="docs/google-play-badge.png" height="40" alt="Get it on Google Play"></a>

## Why this app

There are other apps for webtrees. This one deliberately does not try to cover everything webtrees can do – and it won't in the future either. webtrees in the browser stays the best place for genealogists to record and catalogue everything properly.

The app is for families who build their family tree together, extend it and keep it alive. It keeps things simple, so that everyone – beginner or expert – can use it without instructions. It shows the most important information and deliberately leaves out what is more background knowledge.

What should be easy:

- adding a person and quickly changing a detail
- adding or changing a photo – say, while you're at a family celebration
- showing the relatives you're sitting with someone from the family

Everything else is done in webtrees on the web.

The design is made for the phone: few, reduced elements, with symbols and colours as indicators to save space. The main question is always what else can be left out – not what else can be added.

The [webtrees-contribution-request](https://github.com/Schoaf/webtrees-contribution-request) module goes the same way and makes working together even easier: from a person's page you send a relative a link ("Ask for help"). They open it on their phone, correct or complete what is known and add a photo – no registration, no explanations needed. You see their answer in the app and take over what fits.

With the [webtrees-family-health](https://github.com/Schoaf/webtrees-family-health) module the app also shows the family's health history – the question every doctor asks: *"Any cases of this in your family?"* You record an illness at a person; the app then lists the illnesses of your blood relatives (and those of your children under 18) by category, with relationship, degree, ICD-10 code and age at diagnosis, and marks an early onset. Only blood relatives see an illness – the module decides who sees what, the app shows what it gets.

<img src="docs/screenshots/family_health.png" width="150" alt="Family health">

## Features

- **Connect to any webtrees site** – by entering its address or via the connect link from the site's "App" page (no password needed), also in a subfolder or with pretty URLs; switch between trees
- **Sign in and register** – welcome text and registration settings as configured on the site; optional biometric lock
- **Home** – start person, birthdays this week, responses to "Ask for help"
- **One tab each for Home, Person, Family tree and Search** – an individual always opens on the Person tab, a tree always on the Family tree tab; both start with the start person
- **Search** – live search with photos, lifespans and markers for deceased individuals; add a person right from the search
- **Individuals** – all facts, parents/spouses/children/siblings; relatives open in place with undo/redo; ⋮ menu to ask for help, share as text or link, edit and add a person; copy any value
- **Family tree view** – pannable view of parents, siblings, partners and children; tap to move through the tree, undo/redo, back to the start person in one tap
- **Colours by surname** – the tree coloured by family line, with a legend of the surnames in view; which surnames share a colour (same name, similar spelling or same sound) is set in My account
- **Photos** – swipe through a person's photos; take or pick several at once with title and description; mark the people on a group photo and frame each one's part, which becomes their profile picture; turn a photo taken the wrong way round
- **Edit** – edit facts and photos, add individuals and facts with place autocompletion; changes go through webtrees moderation
- **Offline notes** – facts recorded without a connection are kept and synchronised later
- **Family health** – the family's health history by category, filterable, and the tree with everyone without an illness faded; record an illness at a person (needs [webtrees-family-health](https://github.com/Schoaf/webtrees-family-health))
- **My account** – name, linked individual, start person
- **Legal notice and privacy policy** – the website's own legal pages on the sign-in screen and in My account: webtrees' privacy policy or those of third-party modules such as [hh_legal_notice](https://github.com/hartenthaler/hh_legal_notice), also pages outside webtrees; any module that follows the [legal links contract](https://github.com/hartenthaler/hh_legal_notice/blob/main/docs/legal-links-contract.md) is shown without a change to the app
- **Diagnostic log** – off until you turn it on (in My account or on the sign-in screen); records errors and connections – never contents, passwords or cookies – and sends them via the share sheet
- **English, German, Dutch and Spanish** – follows the device language or can be picked in My account

<p>
<img src="docs/screenshots/home.png" width="150" alt="Home">
<img src="docs/screenshots/search.png" width="150" alt="Search">
<img src="docs/screenshots/person_detail.png" width="150" alt="Individual">
<img src="docs/screenshots/tree_view.png" width="150" alt="Family tree view">
<img src="docs/screenshots/tree_colours.png" width="150" alt="Family tree coloured by surname">
<img src="docs/screenshots/photos.png" width="150" alt="People marked on a photo">
<img src="docs/screenshots/account.png" width="150" alt="My account">
</p>

## Development

Flutter, Riverpod, `dio`, `sqflite`. A local dev server is configured in [`lib/state/app_providers.dart`](lib/state/app_providers.dart).

## Server requirements

| | Minimum version |
|---|---|
| webtrees | 2.2 |
| api4webtrees – app works (older versions are refused with a hint) | **1.13.0** (API level 24) |
| api4webtrees – app appears on the "App" page (connect via link/QR code) | **1.13.1** |
| api4webtrees – welcome text, registration settings, changing your name | **1.14.0** |
| api4webtrees – "waiting for approval" marker | **1.15.0** |
| api4webtrees – hiding links to disabled modules | **1.18.2** |
| api4webtrees – marking people on photos, profile picture from a frame | **1.24.0** (API level 40) |
| api4webtrees – turning a photo | **1.49.0** (API level 69) |
| api4webtrees – legal notice and privacy policy from third-party modules (otherwise webtrees' own privacy policy) | **1.50.0** (API level 70) |
| Family health | the [webtrees-family-health](https://github.com/Schoaf/webtrees-family-health) module |
| Registering inside the app | only the fork [Schoaf/api4webtrees](https://github.com/Schoaf/api4webtrees); elsewhere "Register" opens the site's registration page |

## Buy me a bagel 🥯

Working on this project takes time and money, and the app store fees in particular are a hurdle. If you'd like to support it, buy me a bagel: scan the QR code with your banking app.

<img src="docs/buy-me-a-bagel.png" alt="QR code for a SEPA transfer of 5 euros" width="200">

Andreas Scharf · IBAN DE59 1001 1001 2074 1651 75 · BIC NTSBDEB1XXX

## License

[GPL-3.0](LICENSE). Bundled Roboto font: [OFL-1.1](assets/fonts/OFL.txt).
