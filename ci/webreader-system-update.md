# WebReader OTA no iOS 12

A Build 77 é a primeira com o instalador do iOS na tela **Atualizações do WebReader**. Para o primeiro teste, instale a Build 77 assinada pelo canal de distribuição e depois atualize para a Build 78 pelo botão **Instalar atualização pelo iOS**. O teste começa com um backup da biblioteca e do progresso de leitura.

## Exportação no Mac

1. Cadastre o iPad no Apple Developer. No Xcode, vincule o target `MangaReader12` à equipe com acesso ao App ID `com.example.MangaReader12`.
2. Prepare o projeto com `python3 ci/prepare_webreader_icons.py` e `bash ci/prepare_libwebp_ios.sh`. No target, configure `WEBREADER_SYSTEM_UPDATE_MANIFEST_URL` com a URL HTTPS final do manifesto, como `https://updates.example/webreader/manifest.plist`. Use a mesma URL, equipe e Bundle ID nas duas builds.
3. No esquema `MangaReader12`, gere um archive Release com `CURRENT_PROJECT_VERSION=77`. No Organizer, exporte por **Release Testing**, com um perfil de distribuição ad hoc que inclua o iPad. Confira na exportação se o Xcode conservou o número da build.
4. Gere o manifesto XML no Mac com o comando abaixo. Ele lê os metadados da IPA, confere a assinatura e o perfil incorporado e informa o nome do arquivo esperado no servidor.

```sh
python3 ci/prepare_webreader_system_update.py /caminho/WebReader.ipa \
  --installed-build 76 --output /caminho/manifest.plist
```

## Teste no iPad

1. No servidor HTTPS, coloque a IPA como `WebReader-77.ipa` na mesma pasta da URL configurada para o manifesto. Publique primeiro a IPA e em seguida o manifesto. Confirme que os dois endereços finais retornam HTTP 200 direto, com TLS confiável pelo iOS 12 e MIME `application/octet-stream` para a IPA e `text/xml` para o manifesto. Restrinja o acesso ao canal, já que o perfil na IPA contém identificadores dos dispositivos registrados.
2. No Safari do iPad, abra o link `itms-services://?action=download-manifest&url=URL_DO_MANIFESTO_CODIFICADA` por uma página web do canal. Confirme no iOS e abra o WebReader. Confira o número da build e o acesso à biblioteca. Se o iOS rejeitar a troca de assinatura da Build 76, preserve a instalação e o backup enquanto verifica a mensagem do dispositivo.
3. Repita a exportação com a Build 78. Gere o novo manifesto usando `--installed-build 77` e um caminho de saída novo. Publique a IPA da Build 78 antes de substituir o manifesto no servidor.
4. Na Build 77, abra **Atualizações do WebReader → Instalar atualização pelo iOS**. Confirme as caixas de diálogo do WebReader e do iOS. Abra o app após a instalação e confira a Build 78, a biblioteca e o progresso de leitura.

Referências da Apple

- [Criar um perfil de provisionamento ad hoc](https://developer.apple.com/br/help/account/provisioning-profiles/create-an-ad-hoc-provisioning-profile)
- [Distribuir apps por um site HTTPS](https://support.apple.com/pt-br/guide/deployment/depce7cefc4d/web)
- [Diagnosticar falhas de instalação no iOS](https://developer.apple.com/library/archive/technotes/tn2319/_index.html)
