# Elten Global Communicator. Instrukcja obsługi

[English](en.md) · [O projekcie](../../README.md)

EGK łączy rozmowy z WhatsAppa, Messengera i Telegrama w jednej skrzynce. Każda rozmowa pozostaje przypisana do konta, z którego korzystasz. Wiadomości Eltena mają osobną skrzynkę.

**Zanim się zalogujesz**, pamiętaj, że EGK jest nieoficjalnym klientem. Usługa może ograniczyć dostęp do Twojego konta. Bezpośrednia obsługa Messengera i obie wersje linuksowe są eksperymentalne.

## Instalacja i uruchamianie

W Eltenie 3 otwórz Centrum programów, znajdź **Elten Global Communicator** i zainstaluj wersję beta dla swojej platformy. EGK wymaga Elten API 3.0.5 lub nowszego.

- **Windows** obsługuje wersje x64 i ARM64.
- **Mac** wymaga procesora Apple Silicon i systemu macOS 26 lub nowszego. Przy zapisywaniu sesji zezwól na dostęp do pęku kluczy.
- **Linux** obsługuje wersje x64 i ARM64. Do korzystania z WhatsAppa i Messengera zainstaluj program `/usr/bin/secret-tool` i odblokuj magazyn haseł usługi Secret Service. Telegram wymaga glibc w wersji co najmniej 2.34, `libstdc++.so.6` z obsługą `GLIBCXX_3.4.29` oraz `libgcc_s.so.1`.

Wybierz EGK na liście zainstalowanych programów i naciśnij Enter. Po menu poruszaj się strzałkami. Tab i Shift+Tab przenoszą między polami, a Escape wraca do poprzedniego widoku. Tam, gdzie jest dostępna pomoc, F1 podaje skróty. W układzie klawiatury macOS w Eltenie używaj Command zamiast Ctrl i Option zamiast Alt.

Domyślnie EGK używa języka Eltena. Jeśli go nie obsługuje, wybiera angielski. Aby niezależnie wybrać polski lub angielski, otwórz **Ustawienia → Ogólne → Język aplikacji EGK**.

## Łączenie konta

Przy parowaniu WhatsAppa, rozpoczynaniu rozmowy w WhatsAppie i logowaniu do Telegrama możesz wpisać + lub 00 przed numerem kierunkowym kraju.

W **Ustawieniach** wybierz komunikator. Naciśnij Tab, a następnie Spację, aby go włączyć. Tabem przejdź do pola **Sposób połączenia**, strzałkami wybierz metodę i kolejnym Tabem przejdź do przycisku połączenia. Jeśli EGK zapyta o zapisanie zmian, potwierdź.

- **WhatsApp przez whatsmeow.** Wybierz **Sparuj WhatsApp numerem telefonu** i podaj numer z kierunkowym kraju. Na telefonie w WhatsAppie otwórz listę połączonych urządzeń, wybierz łączenie urządzenia numerem telefonu i wpisz kod podany przez EGK. Wróć do EGK i wybierz **Kod wpisany na telefonie. Sprawdź połączenie**. Kamera nie jest potrzebna.
- **Telegram przez TDLib.** Wybierz **Połącz Telegram przez TDLib**. Wpisz numer z kierunkowym kraju i wykonaj polecenia weryfikacji. Wersja beta z Centrum programów Eltena zawiera rejestrację aplikacji. Nie potrzebujesz własnych danych API. **Sesja jest tymczasowa.** Po ponownym uruchomieniu Eltena lub przeładowaniu EGK trzeba zalogować się ponownie. Po awarii Eltena sprawdź listę aktywnych urządzeń w Telegramie.
- **Messenger przez Messagix.** Wybierz **Połącz Messenger przez Messagix**. Wpisz adres e-mail lub nazwę użytkownika Facebooka, a następnie hasło. Logowanie numerem telefonu jest niedostępne. Zatwierdzaj wyłącznie własne próby logowania. Możesz pominąć PIN kopii i przywrócić historię szyfrowanych rozmów później w ustawieniach Messengera.

Po zamknięciu okna EGK konta pozostają połączone. Aby je rozłączyć, otwórz **Ustawienia → Połączenia**. Domyślnie przy starcie Eltena EGK wznawia zapisane sesje WhatsAppa i Messengera.

### Opcjonalne połączenie przez Beeper Desktop

Uruchom osobno Beeper Desktop, włącz jego lokalne API i wybierz w EGK **Przez Beeper Desktop**. Wykonaj polecenia w przeglądarce i sprawdź nazwę aplikacji, zanim zatwierdzisz dostęp w Beeperze. Zgoda może objąć wszystkie Twoje konta w Beeperze.

Przez Beeper w EGK nie można dzwonić ani odbierać połączeń, nagrywać i odtwarzać wiadomości głosowych, pobierać i wysyłać plików ani tworzyć ankiet. Historia może być niepełna. Wyciszenie rozmowy może nie wyłączyć powiadomień w oryginalnej aplikacji.

## Czytanie i odpowiadanie

W **Skrzynce odbiorczej** wybierz rozmowę i naciśnij Enter. EGK domyślnie pokazuje najnowsze wiadomości na górze i zachowuje wcześniejszy wybór. W ustawieniach ogólnych możesz zmienić **Kolejność wiadomości w rozmowie**.

Pozostawienie zaznaczenia na wiadomości w aktywnej rozmowie przez ponad trzy sekundy lub otwarcie jej Enterem może oznaczyć ją i wcześniejsze wiadomości jako przeczytane. Jeśli zaczniesz od najnowszej wiadomości, odczyt może objąć całą rozmowę.

- **Ctrl+N** rozpoczyna rozmowę. **Ctrl+F** przeszukuje listę rozmów, a w otwartym czacie wczytane wiadomości. **Ctrl+R** odświeża listę.
- **Ctrl+W** na liście wiadomości oznacza jako przeczytane wiadomości do wybranej włącznie. W skrzynce i widżecie oznacza całą rozmowę jako przeczytaną. **Ctrl+U** przechodzi w czacie do pierwszej wczytanej nieprzeczytanej wiadomości.
- **Enter** otwiera pełny tekst. **Ctrl+O** pozwala odpowiedzieć na wybraną wiadomość. Aby napisać nową wiadomość, przejdź Tabem do pola tekstowego. Enter wstawia nowy wiersz. **Ctrl+Enter** wysyła.
- **Ctrl+H** ukrywa rozmowę lokalnie do czasu jej przywrócenia. W menu kontekstowym skrzynki otwórz **Ukryte rozmowy**, wybierz rozmowę i ponownie naciśnij **Ctrl+H**. Po przywróceniu ostatniej rozmowy lista pozostanie otwarta. Zamknij ją klawiszem Escape.

Aby na ekranie głównym Eltena widzieć nieprzeczytane rozmowy, w kategorii **Ustawienia → Ogólne** włącz widżet i zaznacz opcję ukrywania go, gdy nie ma nieprzeczytanych rozmów.

## Planowanie wysyłki

Wpisz tekst bez cytatu. W menu pola edycji lub listy wiadomości wybierz **Zaplanuj wysłanie wiadomości**. Wybierz datę i godzinę według zegara komputera. Elten musi działać, a właściwe konto musi być połączone w ten sam sposób. Po dwóch minutach opóźnienia termin przepada. W głównym menu wybierz **Zaplanowane wiadomości**, aby przejrzeć, usunąć lub ponownie zaplanować działania. Przy niepewnym wyniku wysyłki najpierw sprawdź rozmowę.

W prywatnym czacie przy bezpośrednim połączeniu z WhatsAppem lub Telegramem możesz też zaplanować wysyłkę po wykryciu dostępności albo jednorazowe powiadomienie. Jeśli rozmówca jest już online, działanie może nastąpić od razu. Ustawienia prywatności rozmówcy mogą uniemożliwić wykrycie obecności. W czasie oczekiwania WhatsApp może pokazywać Twoją dostępność, udostępniać nazwę profilu i wysyłać potwierdzenia dostarczenia. Aby zakończyć oczekiwanie, usuń wpis z harmonogramu.

EGK szyfruje lokalny harmonogram osobno dla każdego profilu Eltena. Klucz znajduje się w tym samym katalogu danych. Chroń jego kopie tak jak dane konta. Harmonogram mieści do 100 wpisów, w tym działania zależne od dostępności maksymalnie 16 rozmówców jednocześnie.

## Grupy w WhatsAppie

Przy bezpośrednim połączeniu utwórz grupę z jedną osobą i dodaj kolejne z menu **Uczestnicy i ustawienia grupy**. Nazwa może mieć do 25 znaków. Utworzenie grupy wymaga miejsca na lokalnej liście 200 rozmów. Po wybraniu uczestnika możesz go oznaczyć lub zarządzać jego rolą, jeśli masz odpowiednie uprawnienia. W ustawieniach powiadomień WhatsAppa możesz uwzględnić potwierdzone wzmianki w ostatniej wiadomości wyciszonej grupy.

Gdy WhatsApp potwierdzi możliwość dołączenia i nadal uwzględnia Twoje konto wśród zaproszonych, wybierz **Dołącz do trwającej rozmowy grupowej w WhatsAppie**. To eksperymentalna opcja. Nie powoduje ponownego dzwonienia do grupy. Jeśli stan połączenia się zmienił, otwórz menu ponownie.

## Wiadomości głosowe, pliki i połączenia

Przy włączonych potwierdzeniach odczytu rozpoczęcie odtwarzania otrzymanej wiadomości głosowej w WhatsAppie wysyła potwierdzenie odsłuchu. W ustawieniach WhatsAppa można też włączyć sygnały pisania i nagrywania głosu. EGK pozwala nagrywać, importować i transkrybować materiały dłuższe niż 15 minut. Większe pliki audio wymagają miejsca na dysku. Lokalna transkrypcja przetwarza długie nagrania we fragmentach. Komunikator może ograniczyć rozmiar lub czas trwania wysyłanego pliku.

Poniższe czynności dotyczą połączeń bezpośrednich.

- **Spacja** odtwarza i wstrzymuje wiadomość głosową, plik audio lub ścieżkę dźwiękową filmu. Film wysłany jako dokument można tylko zapisać. Tabem przejdź do załączników i naciśnij Enter na pliku, aby sprawdzić dostępne opcje.
- W kategorii **Ustawienia → Ogólne** wybierz wspólny dla trzech komunikatorów tryb automatycznego odtwarzania wiadomości głosowych. W trybie **Gdy brak dostępnej transkrypcji** sam podpis nagrania w Telegramie nie zatrzymuje odtwarzania. Telegram otrzymuje potwierdzenie odsłuchu, gdy odtwarzacz ruszy.
- **Ctrl+Shift+T** uruchamia lokalną transkrypcję obsługiwanych nagrań w WhatsAppie i Messengerze. Wersja dla Windows x64 zawiera silnik i pyta o pobranie modelu. Na pozostałych platformach potrzebujesz osobnego zgodnego silnika.
- **Ctrl+Shift+R** od razu rozpoczyna nagrywanie. Wybierz **Gotowe** lub naciśnij Escape, aby wrócić do rozmowy, a następnie **Wyślij**, aby wysłać nagranie. Aby wysłać gotowy plik audio, wybierz **Wiadomość głosowa** i wskaż plik w rejestratorze Eltena.
- Po przycisku **Wiadomość głosowa** lub **Wyślij** przejdź Tabem do **Załącz**. Wybierz **Zdjęcie** dla JPEG lub PNG, **Film** dla MP4 (w Telegramie H.264) albo **Dokument/Ankieta** dla plików lub ankiety. Jeśli ankiety są niedostępne, wybierz **Dokumenty**. Na liście **Do wysłania** dodawaj kolejne pliki skrótem **Ctrl+N**. W drzewie plików Spacja pozwala odsłuchać dźwięk, a Enter dodaje jeden plik. Przed wysłaniem sprawdź listę i podpis.
- **Zadzwoń głosowo** od razu rozpoczyna połączenie. W praktyce przetestowano je tylko w WhatsAppie. W Messengerze po nawiązaniu połączenia może zapaść cisza. Na Macu i Linuksie przed pierwszą rozmową głosową w Telegramie wybierz w jego ustawieniach opcję **Biblioteka rozmów głosowych Telegrama**, pobierz bibliotekę i połącz się ponownie. Wiadomości głosowe działają bez niej.

W kategorii **Ustawienia → Przechowywanie multimediów** ogranicz rozmiar i czas przechowywania kopii podręcznych. Ważne pliki zapisz osobno.

## Rozwiązywanie problemów i prywatność

W kategorii **Ustawienia → Diagnostyka połączenia** możesz sprawdzić moduł bezpośredni bez logowania. Po wystąpieniu problemu otwórz **Dziennik techniczny EGK**. Po ponownym uruchomieniu Eltena sprawdź też **Poprzedni dziennik**.

W zgłoszeniu podaj wersje EGK i Eltena, system i architekturę, komunikator, sposób połączenia, wykonane kroki oraz oczekiwany i faktyczny wynik. Dodaj przybliżony czas zdarzenia i tylko związane z nim wpisy dziennika. Usuń dane osobowe i prywatne odnośniki. Nigdy nie publikuj haseł, kodów, PIN-ów kopii, plików sesji ani tokenów. Podejrzenia luk w zabezpieczeniach zgłaszaj prywatnie.

W Eltenie korzystaj z grup betatestowych EGK. Autorka nie przyjmuje zgłoszeń przez wiadomości prywatne. Odpowiedzi pod ogłoszeniami mają dużo niższy priorytet. Możesz także skorzystać z [GitHub Issues](https://github.com/Ar-Anaviel/elten-global-communicator/issues/new/choose). Wybierz zgłoszenie błędu, propozycję zmiany zachowania lub propozycję nowej funkcji. Po aktualizacji sprawdź wynik i dopisz go do pierwotnego zgłoszenia. W sprawach bezpieczeństwa użyj [poufnego formularza GitHub](https://github.com/Ar-Anaviel/elten-global-communicator/security/advisories/new).
