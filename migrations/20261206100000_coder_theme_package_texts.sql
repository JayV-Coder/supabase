-- App 0.113.3: a entrada das Novidades da separação do front em core e tema, nos dez idiomas.

insert into public.translations (locale, key, value) values
  ('en', 'whatsNew.item.themePackage.title', $json$"The look of the app now comes in a theme"$json$::jsonb),
  ('pt-BR', 'whatsNew.item.themePackage.title', $json$"O visual do app agora vem num tema"$json$::jsonb),
  ('es', 'whatsNew.item.themePackage.title', $json$"El aspecto de la app ahora viene en un tema"$json$::jsonb),
  ('zh-CN', 'whatsNew.item.themePackage.title', $json$"应用的外观现在以主题提供"$json$::jsonb),
  ('hi', 'whatsNew.item.themePackage.title', $json$"ऐप का रूप अब एक थीम में आता है"$json$::jsonb),
  ('ar', 'whatsNew.item.themePackage.title', $json$"مظهر التطبيق يأتي الآن في سمة"$json$::jsonb),
  ('fr', 'whatsNew.item.themePackage.title', $json$"L'apparence de l'app est désormais un thème"$json$::jsonb),
  ('ru', 'whatsNew.item.themePackage.title', $json$"Внешний вид приложения теперь задаёт тема"$json$::jsonb),
  ('ja', 'whatsNew.item.themePackage.title', $json$"アプリの見た目がテーマになりました"$json$::jsonb),
  ('de', 'whatsNew.item.themePackage.title', $json$"Das Aussehen der App kommt jetzt aus einem Theme"$json$::jsonb),
  ('en', 'whatsNew.item.themePackage.detail', $json$"Screens, layouts and styles moved into a theme package of their own, separate from how the app works. Nothing changes in what you see; this prepares the app for more themes."$json$::jsonb),
  ('pt-BR', 'whatsNew.item.themePackage.detail', $json$"Telas, layouts e estilos foram para um pacote de tema próprio, separado do funcionamento do app. Nada muda no que você vê; isso prepara o app para outros temas."$json$::jsonb),
  ('es', 'whatsNew.item.themePackage.detail', $json$"Las pantallas, los diseños y los estilos pasaron a un paquete de tema propio, separado del funcionamiento de la app. Nada cambia en lo que ves; esto prepara la app para más temas."$json$::jsonb),
  ('zh-CN', 'whatsNew.item.themePackage.detail', $json$"界面、布局和样式已移入独立的主题包，与应用的运行逻辑分开。你看到的内容不会改变；这为更多主题做好了准备。"$json$::jsonb),
  ('hi', 'whatsNew.item.themePackage.detail', $json$"स्क्रीन, लेआउट और स्टाइल अब ऐप के काम करने के तरीके से अलग, अपने थीम पैकेज में हैं। आपको जो दिखता है उसमें कुछ नहीं बदलता; इससे ऐप और थीमों के लिए तैयार होता है।"$json$::jsonb),
  ('ar', 'whatsNew.item.themePackage.detail', $json$"انتقلت الشاشات والتخطيطات والأنماط إلى حزمة سمة خاصة بها، منفصلة عن طريقة عمل التطبيق. لا يتغير شيء فيما تراه؛ هذا يهيئ التطبيق لمزيد من السمات."$json$::jsonb),
  ('fr', 'whatsNew.item.themePackage.detail', $json$"Les écrans, les mises en page et les styles sont passés dans un paquet de thème à part, séparé du fonctionnement de l'app. Rien ne change dans ce que vous voyez ; cela prépare l'app à d'autres thèmes."$json$::jsonb),
  ('ru', 'whatsNew.item.themePackage.detail', $json$"Экраны, макеты и стили переехали в отдельный пакет темы, независимый от логики приложения. Внешне ничего не меняется; так приложение готовится к новым темам."$json$::jsonb),
  ('ja', 'whatsNew.item.themePackage.detail', $json$"画面、レイアウト、スタイルを、アプリの動作とは別の専用テーマパッケージに移しました。見た目は変わりません。今後のテーマ追加に向けた準備です。"$json$::jsonb),
  ('de', 'whatsNew.item.themePackage.detail', $json$"Bildschirme, Layouts und Stile liegen jetzt in einem eigenen Theme-Paket, getrennt von der Funktionsweise der App. An dem, was du siehst, ändert sich nichts; so ist die App für weitere Themes vorbereitet."$json$::jsonb)
on conflict (locale, key) do update set value = excluded.value;
