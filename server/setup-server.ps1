<#
  FortesDrive — instalação do servidor de armazenamento próprio.

  Este assistente é a versão usada pelo INSTALADOR DO CLIENTE DESKTOP: o
  instalador traz o pacote do servidor (gateway, Docker Compose e Dockerfile)
  nesta mesma pasta e abre este script numa janela própria, para o computador
  inteiro ficar pronto com um único download.

  O que ele faz, em ordem:
    1. instala o Docker Desktop quando falta, abre ele e espera o login e o
       serviço responderem (o login é o que libera o download das imagens);
    2. grava os arquivos do servidor (gateway) na pasta de trabalho;
    3. reaproveita ou cria o segredo de assinatura (.env) e prepara a pasta de
       dados do Nextcloud, que é o que os volumes do Docker usam;
    4. confere a Cloudflare (token, zona e endereço) antes de mexer nos serviços,
       quando o código de instalação está disponível;
    5. libera a porta 8790 (encerrando servidor anterior) e sobe o Nextcloud e
       o gateway em contêineres, esperando os dois responderem;
    6. cria o túnel, grava o token no .env e sobe o serviço cloudflared DENTRO do
       Docker, já apontado para http://gateway:8790 — nada é instalado no Windows;
    7. mostra o endereço e o segredo que devem ser colados no app;
    8. registra a subida automática com o Windows (servidor + túnel), ao ligar
       o computador e a cada entrada na sessão;
    9. guarda o endereço público (cloudflare-hostname.txt) e o token do tunnel
       (cloudflared-token.txt), que é o que a subida automática e o aplicativo usam.

  Nada aqui apaga arquivos já gravados: a pasta ./data e o .env
  existentes são mantidos.

  Para rodar de novo depois (por exemplo, depois de instalar o Docker e
  reiniciar o Windows), use o atalho "FortesDrive — configurar servidor" no
  menu Iniciar, ou rode este arquivo novamente.
#>
[CmdletBinding()]
param(
  # Pasta de trabalho do servidor. Padrão: Desktop\storage-server (a mesma
  # usada pelo instalador .bat, para reaproveitar dados e segredo existentes).
  [string]$Folder = '',
  # Código de instalação gerado na página Armazenamento do app. Com ele o túnel
  # Cloudflare, o endereço público e o segredo do servidor são criados pelo
  # próprio app — nada de painel da Cloudflare nem segredo copiado à mão.
  [string]$InstallCode = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$pacote = $PSScriptRoot
# Pasta de trabalho do servidor: no Windows do dono isto resolve para
# C:\Users\<seu usuario>\Desktop\storage-server — a mesma pasta usada por todas
# as execuções, para reaproveitar dados, segredo e o endereço do túnel.
$areaTrabalho = [Environment]::GetFolderPath('Desktop')
if (-not $areaTrabalho) { $areaTrabalho = Join-Path $env:USERPROFILE 'Desktop' }
$pasta = if ($Folder) { $Folder } else { Join-Path $areaTrabalho 'storage-server' }

# Endereço público fixo do servidor: o Public Hostname do tunnel Cloudflare
# desta instalação (Docker + Cloudflare Tunnel). É gravado em
# cloudflare-hostname.txt e é ele que o app usa em STORAGE_SERVER_URL — não muda
# quando o servidor reinicia.
$dominioPadrao = 'nuvem.fortesdrive.dpdns.org'

function Passo($texto) {
  Write-Host ''
  Write-Host ('=== ' + $texto) -ForegroundColor Cyan
}

function Gravar($caminho, $conteudo) {
  $utf8SemBom = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($caminho, $conteudo, $utf8SemBom)
}

# O .env e os arquivos do tunel sao UTF-8, mas Get-Content no Windows PowerShell
# decodifica como ANSI: "Rômulo" voltava como "RÃ´mulo" e a pasta de dados
# apontava para um usuario que nao existe (o Docker recusava com "Access is
# denied", o servidor nao subia e o tunel respondia 502). Tudo aqui e lido e
# gravado em UTF-8.
function Ler-TextoUtf8($caminho) {
  if (-not (Test-Path -LiteralPath $caminho)) { return '' }
  return [System.IO.File]::ReadAllText($caminho, [System.Text.Encoding]::UTF8)
}

function Desfazer-CaminhoCorrompido($texto) {
  if (-not $texto) { return $texto }
  $bytes = [System.Text.Encoding]::GetEncoding(28591).GetBytes($texto)
  return [System.Text.Encoding]::UTF8.GetString($bytes)
}

# Conserta o caminho que uma instalacao anterior deixou corrompido e, quando
# nenhum candidato serve, usa a pasta padrao.
function Resolver-CaminhoPasta($valor, $padrao) {
  if (-not $valor) { return $padrao }
  $base = ([string]$valor).Trim().Trim('"')
  if (-not $base) { return $padrao }
  $candidatos = @($base, (Desfazer-CaminhoCorrompido $base), (Desfazer-CaminhoCorrompido (Desfazer-CaminhoCorrompido $base)))
  foreach ($candidato in $candidatos) { if ($candidato -and (Test-Path -LiteralPath $candidato)) { return $candidato } }
  foreach ($candidato in $candidatos) { if ($candidato -and (Test-Path -LiteralPath (Split-Path -Parent $candidato))) { return $candidato } }
  return $padrao
}

# Janela do Windows para escolher uma pasta (com botao de criar pasta nova).
# Quando a janela nao pode ser aberta, cai na digitacao do caminho — o
# instalador nunca trava por causa disso.
function Escolher-Pasta($titulo, $inicial) {
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    $janela = New-Object System.Windows.Forms.Form
    $janela.TopMost = $true
    $janela.ShowInTaskbar = $false
    $janela.WindowState = 'Minimized'
    $janela.FormBorderStyle = 'None'
    $dialogo = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialogo.Description = $titulo
    $dialogo.ShowNewFolderButton = $true
    if ($inicial -and (Test-Path -LiteralPath $inicial)) { $dialogo.SelectedPath = $inicial }
    $escolha = $dialogo.ShowDialog($janela)
    $escolhida = $dialogo.SelectedPath
    $dialogo.Dispose()
    $janela.Dispose()
    if ($escolha -eq [System.Windows.Forms.DialogResult]::OK -and $escolhida) { return $escolhida.TrimEnd('\') }
  } catch {
    Write-Host ('[AVISO] A janela de pastas nao abriu: ' + $_.Exception.Message) -ForegroundColor Yellow
  }
  Write-Host $titulo
  $digitada = Read-Host ('Caminho da pasta (Enter = ' + $inicial + ')')
  if ($digitada) { return $digitada.Trim().Trim('"').TrimEnd('\') }
  return $inicial
}

# --- Provisionamento do tunel pelo proprio app ------------------------------
# Com o codigo de instalacao (pagina Armazenamento do app), o app cria o tunel
# Cloudflare, aponta o Public Hostname para o gateway do Docker, cria o DNS e
# guarda o segredo de assinatura deste computador. O instalador recebe apenas o
# token do tunel e o endereco: nenhuma etapa no painel da Cloudflare.
#
# A acao "validate" so confere (token, zona e endereco) e nao altera nada: e a
# checagem feita antes de os servicos subirem. A acao "provision" cria ou
# reaproveita o tunel e devolve o token do conector.
$script:servidorProvisionado = $false

function Provisionar-Servidor($codigo, $acao) {
  $resultado = @{ ok = $false; mensagem = ''; hostname = ''; token = '' }
  $corpo = @{ action = $acao; code = $codigo; signingSecret = $segredo; label = $env:COMPUTERNAME } | ConvertTo-Json -Compress
  try {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($corpo)
    $resposta = Invoke-RestMethod -Uri 'https://fortesdrive.base44.app/functions/provisionServer' -Method Post -ContentType 'application/json; charset=utf-8' -Body $bytes -TimeoutSec 180
  } catch {
    $detalhe = $_.Exception.Message
    try {
      $fluxo = $_.Exception.Response.GetResponseStream()
      if ($fluxo) {
        $leitor = New-Object System.IO.StreamReader($fluxo)
        $texto = $leitor.ReadToEnd()
        $leitor.Dispose()
        if ($texto) {
          $erro = $texto | ConvertFrom-Json
          if ($erro.message) { $detalhe = [string]$erro.message }
        }
      }
    } catch { }
    $resultado.mensagem = 'Nao consegui falar com o app agora: ' + $detalhe
    return $resultado
  }
  if ($resposta.ok -and $resposta.hostname) {
    $resultado.ok = $true
    $resultado.hostname = [string]$resposta.hostname
    if ($resposta.tunnelToken) { $resultado.token = [string]$resposta.tunnelToken }
    $resultado.mensagem = [string]$resposta.message
    return $resultado
  }
  $resultado.mensagem = if ($resposta.message) { [string]$resposta.message } else { 'O app nao conseguiu preparar este servidor agora.' }
  return $resultado
}

function Ler-CodigoInstalacao {
  if ($InstallCode) { return ([string]$InstallCode).Trim() }
  # Pasta do servidor e, depois, o codigo digitado no instalador (que fica na
  # pasta do FortesDrive em %APPDATA%). Assim o modo servidor fica pronto sem
  # ninguem digitar o codigo de novo.
  $arquivos = @(
    (Join-Path $pasta 'codigo-instalacao.txt'),
    (Join-Path $env:APPDATA 'FortesDrive\codigo-instalacao.txt')
  )
  foreach ($arquivoCodigo in $arquivos) {
    if (Test-Path -LiteralPath $arquivoCodigo) {
      $lido = (Ler-TextoUtf8 $arquivoCodigo).Trim()
      if ($lido) { return $lido }
    }
  }
  return ''
}

Write-Host ''
Write-Host '=====================================================' -ForegroundColor Cyan
Write-Host '  FortesDrive - servidor de armazenamento' -ForegroundColor Cyan
Write-Host '  instalacao junto com o cliente desktop' -ForegroundColor Cyan
Write-Host '=====================================================' -ForegroundColor Cyan

# ---------------------------------------------------------------------
#  1/6 Docker Desktop
# ---------------------------------------------------------------------
Passo '1/6 Preparando o Docker Desktop'

# O comando pode nao aparecer no PATH desta janela logo depois de instalar:
# por isso o caminho do programa e procurado tambem na mao.
function Achar-Docker {
  # O PATH desta janela nao conhece um Docker recem-instalado: atualiza antes,
  # para os comandos "docker ..." do resto do assistente funcionarem tambem.
  $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
  $comando = Get-Command docker -ErrorAction SilentlyContinue
  if ($comando) { return $comando.Source }
  foreach ($candidato in @(
      (Join-Path $env:ProgramFiles 'Docker\Docker\resources\bin\docker.exe'),
      (Join-Path $env:LOCALAPPDATA 'Docker\Docker\resources\bin\docker.exe')
    )) {
    if (Test-Path -LiteralPath $candidato) { return $candidato }
  }
  return $null
}

# Abre a janela do Docker Desktop: e nela que o usuario aceita os termos, entra
# com a conta e ve o servico ficar pronto.
function Abrir-DockerDesktop {
  foreach ($candidato in @(
      (Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'),
      (Join-Path $env:LOCALAPPDATA 'Docker\Docker Desktop.exe')
    )) {
    if (Test-Path -LiteralPath $candidato) {
      Start-Process -FilePath $candidato
      return $true
    }
  }
  return $false
}

$script:dockerCli = Achar-Docker

if (-not $script:dockerCli) {
  Write-Host 'O Docker Desktop ainda nao esta instalado neste computador.' -ForegroundColor Yellow
  Write-Host 'Baixando o instalador oficial do Docker (nao precisa procurar no site)...'
  $instaladorDocker = Join-Path $env:TEMP 'DockerDesktopInstaller.exe'
  $baixouDocker = $false
  try {
    Invoke-WebRequest 'https://desktop.docker.com/win/main/amd64/Docker%20Desktop%20Installer.exe' -OutFile $instaladorDocker -UseBasicParsing -TimeoutSec 3600
    $baixouDocker = $true
  } catch {
    Write-Host ('[AVISO] Nao consegui baixar o instalador do Docker: ' + $_.Exception.Message) -ForegroundColor Yellow
  }
  if ($baixouDocker) {
    Write-Host 'Instalando o Docker Desktop (pode levar alguns minutos)...' -ForegroundColor Cyan
    # Instalacao silenciosa ja com o backend WSL 2: e esse backend que dispensa
    # o compartilhamento manual de pastas e deixa o disco dos dados visivel para
    # os containers. Sem --backend, o Docker pode escolher o Hyper-V e a gravacao
    # falharia com "Access is denied" ate alguem configurar isso na mao.
    Start-Process -FilePath $instaladorDocker -ArgumentList 'install', '--quiet', '--accept-license', '--backend=wsl-2' -Wait
    $script:dockerCli = Achar-Docker
    if (-not $script:dockerCli) {
      # Instalacao silenciosa sem caminho: abre o assistente, para o usuario
      # resolver o WSL 2 e o reinicio quando o Docker pedir.
      Write-Host 'Abrindo o assistente do Docker Desktop (mantenha a opcao do WSL 2 marcada)...' -ForegroundColor Cyan
      Start-Process -FilePath $instaladorDocker -Wait
      $script:dockerCli = Achar-Docker
    }
  } else {
    Start-Process 'https://www.docker.com/products/docker-desktop'
  }
  if (-not $script:dockerCli) {
    Write-Host '[ERRO] O Docker Desktop nao ficou instalado. Rode o instalador dele,' -ForegroundColor Red
    Write-Host 'reinicie o Windows se ele pedir e use de novo o atalho' -ForegroundColor Red
    Write-Host '"FortesDrive - configurar servidor" no menu Iniciar.' -ForegroundColor Red
    exit 2
  }
  Write-Host 'Docker Desktop instalado.' -ForegroundColor Green
}

# O Docker escreve o progresso dele no canal de erro do PowerShell. Quando esse
# texto e redirecionado, o PowerShell o transforma em erro de verdade e, com
# $ErrorActionPreference = 'Stop' (usado aqui para parar em falhas reais), isso
# encerraria o assistente no meio da instalacao. Por isso os comandos
# silenciosos do Docker passam por este atalho, com a preferencia local em
# 'Continue': quem decide se falhou e o codigo de saida.
function Invoke-DockerSilencioso {
  $antes = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { & $script:dockerCli @args 2>&1 | Out-Null } finally { $ErrorActionPreference = $antes }
  return $LASTEXITCODE
}

# Mesma ideia, devolvendo o codigo junto com o texto: e assim que o limite de
# downloads do Docker Hub (que aparece quando nao ha login) fica reconhecido.
function Invoke-DockerComSaida {
  $antes = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $codigo = 1
  $saida = ''
  try {
    $saida = (& $script:dockerCli @args 2>&1 | Out-String)
    $codigo = $LASTEXITCODE
  } finally { $ErrorActionPreference = $antes }
  return @{ codigo = $codigo; saida = $saida }
}

# Espera o SERVICO do Docker responder (o login e outra coisa: o Docker
# funciona sem conta, mas e a conta que libera o download das imagens).
function Esperar-DockerPronto($segundos) {
  $voltas = [int][math]::Ceiling($segundos / 5)
  for ($i = 1; $i -le $voltas; $i++) {
    Start-Sleep -Seconds 5
    if ((Invoke-DockerSilencioso info) -eq 0) { return $true }
    if ($i % 6 -eq 0) { Write-Host ('  ainda aguardando o Docker... (' + ($i * 5) + 's)') }
  }
  return $false
}

if ((Invoke-DockerSilencioso info) -ne 0) {
  Write-Host ''
  Write-Host 'Abrindo o Docker Desktop...' -ForegroundColor Cyan
  if (-not (Abrir-DockerDesktop)) {
    Write-Host '[ERRO] Nao encontrei o Docker Desktop para abrir. Abra ele pelo menu Iniciar' -ForegroundColor Red
    Write-Host 'e rode de novo o atalho "FortesDrive - configurar servidor".' -ForegroundColor Red
    exit 2
  }
  Write-Host ''
  Write-Host '  Na janela do Docker Desktop que abriu:' -ForegroundColor Yellow
  Write-Host '    1. aceite os termos de uso, se ele pedir;' -ForegroundColor Yellow
  Write-Host '    2. entre com a sua conta Docker (ou crie uma gratuita): sem login o' -ForegroundColor Yellow
  Write-Host '       Docker Hub limita o download das imagens do Nextcloud;' -ForegroundColor Yellow
  Write-Host '    3. espere aparecer que o Docker esta rodando e volte para esta janela.' -ForegroundColor Yellow
  Write-Host ''
  Write-Host 'A instalacao continua sozinha assim que o Docker responder.' -ForegroundColor Cyan
  while (-not (Esperar-DockerPronto 300)) {
    $tentar = Read-Host 'O Docker ainda nao respondeu. Tentar de novo? [S/n]'
    if ($tentar -match '^(n|nao|não)$') {
      Write-Host '[ERRO] O Docker Desktop nao ficou pronto. Abra ele, reinicie o Windows se pedir,' -ForegroundColor Red
      Write-Host 'e rode de novo o atalho "FortesDrive - configurar servidor".' -ForegroundColor Red
      exit 2
    }
    Abrir-DockerDesktop | Out-Null
  }
}
Write-Host 'Docker respondendo.' -ForegroundColor Green

# --- Configuracao do Docker que o servidor exige ---------------------------
# Nextcloud, banco, cache e tunel sao imagens Linux. Conferir isso agora evita
# a instalacao ir longe e parar no "docker compose" com uma mensagem que nao diz
# o que fazer.
function Garantir-MotorLinux {
  $atual = Invoke-DockerComSaida info --format '{{.OSType}}'
  if ($atual.codigo -eq 0 -and $atual.saida -match 'linux') { return $true }
  # Contexto da linha de comando: e a troca possivel sem clicar no icone.
  Invoke-DockerSilencioso context use desktop-linux | Out-Null
  Start-Sleep -Seconds 3
  $depois = Invoke-DockerComSaida info --format '{{.OSType}}'
  return ($depois.codigo -eq 0 -and $depois.saida -match 'linux')
}

if (Garantir-MotorLinux) {
  Write-Host 'Docker no modo de conteineres Linux.' -ForegroundColor Green
} else {
  Write-Host '[ATENCAO] O Docker Desktop esta no modo de conteineres Windows.' -ForegroundColor Yellow
  Write-Host '  O armazenamento e o tunel sao imagens Linux. Na bandeja do Windows, clique' -ForegroundColor Yellow
  Write-Host '  no icone do Docker e escolha "Switch to Linux containers"; a instalacao' -ForegroundColor Yellow
  Write-Host '  continua e esta conferencia se repete na proxima execucao do atalho.' -ForegroundColor Yellow
}

if ((Invoke-DockerComSaida compose version).codigo -eq 0) {
  Write-Host 'Docker Compose disponivel.' -ForegroundColor Green
} else {
  Write-Host '[ATENCAO] O Docker Compose nao respondeu. Atualize o Docker Desktop' -ForegroundColor Yellow
  Write-Host '  (Settings > Software updates) e rode este atalho de novo.' -ForegroundColor Yellow
}

# ---------------------------------------------------------------------
#  2/6 Arquivos do servidor (vem do proprio instalador)
# ---------------------------------------------------------------------
Passo ('2/6 Gravando os arquivos em ' + $pasta)
$origemCompose = Join-Path $pacote 'docker-compose.yml'
$origemGateway = Join-Path $pacote 'gateway\server.js'
$origemNextcloud = Join-Path $pacote 'gateway\nextcloud.js'
# A copia de seguranca do gateway roda no proprio conteiner: sem este arquivo a
# imagem nem e montada ("backup.js: not found") e o servidor nao sobe.
$origemBackup = Join-Path $pacote 'gateway\backup.js'
$origemDockerfile = Join-Path $pacote 'gateway\Dockerfile'
foreach ($arquivo in @($origemCompose, $origemGateway, $origemNextcloud, $origemBackup, $origemDockerfile)) {
  if (-not (Test-Path $arquivo)) {
    Write-Host ('[ERRO] Pacote do servidor incompleto: faltou ' + $arquivo) -ForegroundColor Red
    exit 1
  }
}

New-Item -ItemType Directory -Force $pasta | Out-Null
New-Item -ItemType Directory -Force (Join-Path $pasta 'gateway') | Out-Null
New-Item -ItemType Directory -Force (Join-Path $pasta 'data') | Out-Null
New-Item -ItemType Directory -Force (Join-Path $pasta 'tmp') | Out-Null
$composeAtual = Join-Path $pasta 'docker-compose.yml'
$legado = (Test-Path $composeAtual) -and ((Get-Content -Raw -LiteralPath $composeAtual) -match '(?i)seaweedfs')
if ($legado) {
  # Migracao de binarios exige processo proprio: nunca troca o backend existente.
  Write-Host 'Armazenamento existente preservado, sem migracao nem troca de volumes.' -ForegroundColor Green
  $reparoUpload = Join-Path $pacote 'repair-uploads.bat'
  if (-not (Test-Path -LiteralPath $reparoUpload)) { throw 'Pacote de correcao de upload ausente. O armazenamento existente foi preservado.' }
  & $reparoUpload $pasta 'patch-only'
  if ($LASTEXITCODE -ne 0) { throw 'Nao foi possivel atualizar os uploads do servidor existente. Os dados foram preservados.' }
} else {
  Gravar $composeAtual ([System.IO.File]::ReadAllText($origemCompose, [System.Text.Encoding]::UTF8))
  Gravar (Join-Path $pasta 'gateway\server.js') ([System.IO.File]::ReadAllText($origemGateway, [System.Text.Encoding]::UTF8))
  Gravar (Join-Path $pasta 'gateway\nextcloud.js') ([System.IO.File]::ReadAllText($origemNextcloud, [System.Text.Encoding]::UTF8))
  Gravar (Join-Path $pasta 'gateway\backup.js') ([System.IO.File]::ReadAllText($origemBackup, [System.Text.Encoding]::UTF8))
  Gravar (Join-Path $pasta 'gateway\Dockerfile') ([System.IO.File]::ReadAllText($origemDockerfile, [System.Text.Encoding]::UTF8))
}
Write-Host 'Arquivos gravados.' -ForegroundColor Green

# ---------------------------------------------------------------------
#  3/6 Pasta raiz e segredo de assinatura (.env)
# ---------------------------------------------------------------------
# A unica escolha do instalador: onde ficam os seus arquivos neste computador.
# Portas (9333/8888/8790), token interno (STORAGE_SIGNING_SECRET) e servicos ja
# vem prontos de fabrica.
$configClienteRaiz = Join-Path $env:APPDATA 'FortesDrive\fortesdrive-native-v2.json'
$pastaPadrao = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'FortesDrive'

# O arquivo do cliente é UTF-8. Lido com Get-Content -Raw (que no Windows
# PowerShell decodifica como ANSI), "Rômulo" voltaria como "RÃ´mulo" e a pasta
# apontaria para um usuário que não existe — por isso a leitura explícita.
function Ler-JsonUtf8($caminho) {
  if (-not (Test-Path $caminho)) { return $null }
  try { return ([System.IO.File]::ReadAllText($caminho, [System.Text.Encoding]::UTF8)) | ConvertFrom-Json } catch { return $null }
}

$raiz = ''
$configPendente = Join-Path (Split-Path $configClienteRaiz) 'fortesdrive-setup.json'
$configLida = Ler-JsonUtf8 $configPendente
if (-not $configLida -or -not $configLida.watchFolder) { $configLida = Ler-JsonUtf8 $configClienteRaiz }
if ($configLida -and $configLida.watchFolder) { $raiz = [string]$configLida.watchFolder }

# Conserta a pasta que uma instalação anterior deixou com o nome do usuário
# corrompido (C:\Users\RÃ´mulo\... -> C:\Users\Rômulo\...).
if ($raiz -match '^[A-Za-z]:\\Users\\[^\\]+') { $raiz = $raiz -replace '^[A-Za-z]:\\Users\\[^\\]+', $env:USERPROFILE }

if (-not $raiz) { $raiz = $pastaPadrao }
Write-Host ''
Write-Host ('Pasta de sincronizacao atual neste computador: ' + $raiz) -ForegroundColor Cyan
# O usuario escolhe onde os arquivos ficam (janela de pastas do Windows). A
# pasta e criada aqui, no perfil de quem esta instalando.
if (-not $configLida -or -not $configLida.watchFolder) {
  $escolhida = Escolher-Pasta 'Escolha a pasta onde seus arquivos serao salvos e sincronizados' $raiz
  if ($escolhida) { $raiz = $escolhida }
}

# Caminho que não pode ser usado (usuário inexistente, disco removido) não
# interrompe a instalação: cai na pasta padrão e segue.
try {
  New-Item -ItemType Directory -Force $raiz | Out-Null
} catch {
  Write-Host ('[AVISO] Nao consegui usar a pasta "' + $raiz + '". Usando ' + $pastaPadrao) -ForegroundColor Yellow
  $raiz = $pastaPadrao
  New-Item -ItemType Directory -Force $raiz | Out-Null
}
Write-Host ('Pasta raiz definida: ' + $raiz) -ForegroundColor Green

# Entrega separada: nunca regrava o banco de manifestos de um cliente aberto.
# O cliente aplica a raiz em memoria e reinicia o monitoramento, mesmo se ja
# estiver na bandeja. O pedido so e removido depois de aplicado com sucesso.
New-Item -ItemType Directory -Force (Split-Path $configPendente) | Out-Null
Gravar $configPendente (@{ watchFolder = $raiz; machineRole = 'server' } | ConvertTo-Json -Compress)
Write-Host 'Pasta entregue ao cliente de sincronizacao.' -ForegroundColor Green

# Os arquivos ficam no MESMO DISCO escolhido, em uma pasta propria — nunca
# dentro da pasta sincronizada, para o agente nao reenviar para a nuvem o que o
# servidor ja guarda.
$pastaDados = Join-Path $pasta 'data'
$discoRaiz = ''
if ($raiz -match '^([A-Za-z]):') { $discoRaiz = $Matches[1] + ':' }
$discoServidor = ''
if ($pasta -match '^([A-Za-z]):') { $discoServidor = $Matches[1] + ':' }
if ($discoRaiz -and $discoServidor -and ($discoRaiz -ne $discoServidor)) {
  $pastaDados = $discoRaiz + '\FortesDriveServer\data'
}

Passo '3/6 Segredo de assinatura'
$envFile = Join-Path $pasta '.env'
$linhas = @((Ler-TextoUtf8 $envFile) -split "\r?\n" | Where-Object { $_ -ne '' })
$atual = ($linhas | Where-Object { $_ -match '^\s*STORAGE_SIGNING_SECRET\s*=\s*\S' } | ForEach-Object { ($_ -split '=', 2)[1].Trim() } | Select-Object -First 1)
if ($atual -and $atual.Length -ge 16) {
  $segredo = $atual
  Write-Host 'Segredo que ja existia foi reaproveitado.' -ForegroundColor Green
} else {
  $bytes = New-Object 'byte[]' 32
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $segredo = -join ($bytes | ForEach-Object { $_.ToString('x2') })
  $outras = @($linhas | Where-Object { $_ -match '\S' -and $_ -notmatch '^\s*STORAGE_SIGNING_SECRET\s*=' })
  Gravar $envFile ((@('STORAGE_SIGNING_SECRET=' + $segredo) + $outras) -join "`r`n")
  Write-Host 'Segredo novo criado no arquivo .env.' -ForegroundColor Green
}

# Preserva a pasta ja escolhida e o segredo, inclusive na primeira instalacao.
$dadosExistentes = ($linhas | Where-Object { $_ -match '^\s*FD_DATA_DIR\s*=\s*\S' } | ForEach-Object { ($_ -split '=', 2)[1] } | Select-Object -First 1)
if (-not $dadosExistentes) { $dadosExistentes = (Ler-TextoUtf8 (Join-Path $pasta 'data-dir.txt')).Trim() }
$pastaDados = Resolver-CaminhoPasta $dadosExistentes $pastaDados
# New-Item nao tem parametro LiteralPath. A API cria sem interpretar curingas.
[IO.Directory]::CreateDirectory($pastaDados) | Out-Null
$linhasEnv = @($linhas | Where-Object { $_ -match '\S' -and $_ -notmatch '^\s*(STORAGE_SIGNING_SECRET|FD_DATA_DIR|MAX_UPLOAD_BYTES|MAX_CONCURRENT_UPLOADS|RATE_LIMIT_PER_MINUTE|NEXTCLOUD_USER|NEXTCLOUD_ADMIN_USER|NEXTCLOUD_ADMIN_PASSWORD|NEXTCLOUD_DB_PASSWORD|NEXTCLOUD_DB_ROOT_PASSWORD|NEXTCLOUD_APP_PASSWORD)\s*=' })

# --- Nextcloud: credenciais do armazenamento ---------------------------
# A conta do Nextcloud é a dona dos arquivos e é ela que o gateway usa por
# WebDAV. Estes valores valem na PRIMEIRA subida (é quando o Nextcloud cria a
# conta e o banco); depois disso eles precisam continuar iguais, por isso um
# valor que já existe é sempre reaproveitado.
function Manter-Ou-Gerar($nome, $tamanho) {
  $existente = ($linhas | Where-Object { $_ -match ('^\s*' + $nome + '\s*=\s*\S') } | ForEach-Object { ($_ -split '=', 2)[1].Trim() } | Select-Object -First 1)
  if ($existente) { return $existente }
  $bytes = New-Object 'byte[]' $tamanho
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  return (-join ($bytes | ForEach-Object { $_.ToString('x2') }))
}

$usuarioNextcloud = Manter-Ou-Gerar 'NEXTCLOUD_ADMIN_USER' 0
if (-not $usuarioNextcloud) { $usuarioNextcloud = 'fortesdrive' }
$senhaNextcloud = Manter-Ou-Gerar 'NEXTCLOUD_ADMIN_PASSWORD' 18
# O gateway entra no Nextcloud por WebDAV com esta mesma conta, então a senha de
# aplicativo é a senha da conta — não existe um segundo cadastro para manter.
$senhaAppNextcloud = $senhaNextcloud
$senhaBanco = Manter-Ou-Gerar 'NEXTCLOUD_DB_PASSWORD' 18
$senhaBancoRaiz = Manter-Ou-Gerar 'NEXTCLOUD_DB_ROOT_PASSWORD' 18

$linhasEnv = @(
  ('STORAGE_SIGNING_SECRET=' + $segredo),
  'MAX_CONCURRENT_UPLOADS=64',
  'RATE_LIMIT_PER_MINUTE=60000',
  ('NEXTCLOUD_ADMIN_USER=' + $usuarioNextcloud),
  ('NEXTCLOUD_ADMIN_PASSWORD=' + $senhaNextcloud),
  # NEXTCLOUD_USER é o nome que o gateway lê. Sem esta linha ele não se
  # considerava configurado e gravava na pasta local em vez do Nextcloud.
  ('NEXTCLOUD_USER=' + $usuarioNextcloud),
  ('NEXTCLOUD_APP_PASSWORD=' + $senhaAppNextcloud),
  ('NEXTCLOUD_DB_PASSWORD=' + $senhaBanco),
  ('NEXTCLOUD_DB_ROOT_PASSWORD=' + $senhaBancoRaiz),
  # A pasta escolhida vale para todos os serviços (Nextcloud, banco, redis e
  # gateway): o Compose lê esta variável do .env em cada volume.
  ('FD_DATA_DIR=' + ($pastaDados -replace '\\', '/'))
) + $linhasEnv
Gravar (Join-Path $pasta 'data-dir.txt') $pastaDados
$pastaDadosPadrao = Join-Path $pasta 'data'
# A pasta dos dados vai no .env (FD_DATA_DIR) e vale para todos os serviços.
# Nenhum volume precisa ser editado à mão no Compose, e uma pasta escolhida em
# outro disco continua sendo respeitada nas próximas execuções.
if (-not (Ler-TextoUtf8 $composeAtual).Contains('FD_DATA_DIR') -and -not $legado) {
  Write-Host '[AVISO] O Compose do servidor nao usa FD_DATA_DIR: confira a pasta dos dados antes de subir.' -ForegroundColor Yellow
}
Gravar $envFile ($linhasEnv -join "`r`n")
Write-Host ('Pasta dos dados do armazenamento: ' + $pastaDados) -ForegroundColor Green

# --- Conferencia da Cloudflare, antes de mexer em qualquer servico ----------
# Com o codigo de instalacao, o app confere agora se consegue publicar este
# servidor (token, zona e endereco). Um problema na Cloudflare aparece antes de o
# instalador reiniciar qualquer servico, e o tunel que ja funciona neste
# computador nunca e trocado por causa de uma configuracao incompleta.
$script:tunelOk = $true
$codigoInstalacao = Ler-CodigoInstalacao
if ($codigoInstalacao) {
  Write-Host ''
  Write-Host 'Conferindo a Cloudflare (token, dominio e endereco) antes de subir os servicos...' -ForegroundColor Cyan
  $conferencia = Provisionar-Servidor $codigoInstalacao 'validate'
  if ($conferencia.ok) {
    Write-Host ('Cloudflare pronta: o servidor sera publicado em https://' + $conferencia.hostname) -ForegroundColor Green
  } else {
    $script:tunelOk = $false
    Write-Host '[AVISO] A Cloudflare ainda nao pode publicar este servidor:' -ForegroundColor Yellow
    Write-Host ('  ' + $conferencia.mensagem) -ForegroundColor Yellow
    if ($tokenTunel) {
      Write-Host '  O tunel que ja esta configurado neste computador continua como esta.' -ForegroundColor Yellow
    } else {
      Write-Host '  O servidor de arquivos sobe normalmente; o tunel fica pendente.' -ForegroundColor Yellow
      Write-Host '  Corrija o que faltar no app (Armazenamento > Diagnosticar) e rode este atalho de novo.' -ForegroundColor Yellow
    }
  }
}

# ---------------------------------------------------------------------
#  4/6 Sobe os servicos
# ---------------------------------------------------------------------
Passo '4/6 Subindo o servidor e o Nextcloud (a primeira vez baixa as imagens e leva alguns minutos)'

# Um servidor anterior — de outra pasta, de uma versao antiga ou aberto a mao —
# pode estar preso na porta 8790, e ai o Docker recusa a subida com
# "port is already allocated". Este passo encerra o servidor antigo antes de
# subir o novo. Nada e apagado: os dados continuam em ./data e o segredo no .env.
function Liberar-Porta8790 {
  Push-Location $pasta
  # O perfil "tunnel" entra no down: sem ele, o container do túnel ficaria de pé
  # segurando a conexão antiga enquanto o resto sobe de novo.
  Invoke-DockerSilencioso compose --profile tunnel down --remove-orphans | Out-Null
  Pop-Location

  # Nomes usados por instalacoes antigas do servidor.
  foreach ($nome in @('master', 'volume1', 'volume2', 'filer', 'gateway', 'caddy', 'seaweedfs')) {
    Invoke-DockerSilencioso rm -f $nome | Out-Null
  }

  $encerrados = 0
  foreach ($id in @(docker ps -aq --filter 'publish=8790')) {
    Invoke-DockerSilencioso rm -f $id | Out-Null
    $encerrados += 1
  }

  # Gateway antigo aberto fora do Docker (mesmo programa, mesma porta).
  foreach ($id in @(Get-NetTCPConnection -LocalPort 8790 -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique)) {
    $proc = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $id) -ErrorAction SilentlyContinue
    if ($proc -and $proc.Name -match '^node' -and $proc.CommandLine -match 'server\.js') {
      Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
      Write-Host 'Encerrando um servidor FortesDrive antigo que estava aberto fora do Docker.' -ForegroundColor Yellow
      $encerrados += 1
    }
  }

  return $encerrados
}

$encerrados = Liberar-Porta8790
if ($encerrados -gt 0) {
  Write-Host ('Servidor anterior encerrado para liberar a porta 8790 (' + $encerrados + ' item(ns)).') -ForegroundColor Green
}

# Baixar as imagens antes de subir tira a espera silenciosa: sem isso o
# "docker compose up" fica minutos sem escrever nada baixando o Nextcloud
# (cerca de 1 GB) e parece que a instalacao travou.
Write-Host 'Baixando as imagens do servidor (so na primeira vez ou quando houver atualizacao)...'
Push-Location $pasta
Invoke-DockerComSaida compose pull | Out-Null
Pop-Location

Push-Location $pasta
$subida = Invoke-DockerComSaida compose up -d --build
Pop-Location
$subiu = ($subida.codigo -eq 0)

# Se a porta estava presa por algo que so apareceu agora, libera de novo e
# tenta uma segunda vez, em vez de desistir na primeira tentativa.
if (-not $subiu -and $subida.saida -notmatch '(?i)toomanyrequests|rate limit|unauthorized|pull access denied') {
  Write-Host ''
  Write-Host 'A subida falhou. Liberando a porta 8790 de novo e tentando uma segunda vez...' -ForegroundColor Yellow
  Liberar-Porta8790 | Out-Null
  Start-Sleep -Seconds 3
  Push-Location $pasta
  $subida = Invoke-DockerComSaida compose up -d --build
  Pop-Location
  $subiu = ($subida.codigo -eq 0)
}

# O Docker funciona sem conta, mas o Docker Hub limita os downloads de quem nao
# esta logado: nesse caso o proprio Docker Desktop resolve, com o login.
if (-not $subiu -and $subida.saida -match '(?i)toomanyrequests|rate limit|unauthorized|pull access denied') {
  Write-Host ''
  Write-Host 'O Docker Hub recusou o download das imagens (limite de quem nao esta logado).' -ForegroundColor Yellow
  Write-Host 'Abra o Docker Desktop, entre com a sua conta Docker e volte para esta janela.' -ForegroundColor Yellow
  Abrir-DockerDesktop | Out-Null
  Read-Host 'Pressione Enter depois de entrar no Docker Desktop'
  Push-Location $pasta
  $subida = Invoke-DockerComSaida compose up -d --build
  Pop-Location
  $subiu = ($subida.codigo -eq 0)
}

if (-not $subiu) {
  Write-Host '[ERRO] O docker compose falhou. Ultimas mensagens recebidas:' -ForegroundColor Red
  if ($subida.saida) {
    @($subida.saida -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 25) | ForEach-Object { Write-Host ('  ' + $_) }
  }
  Write-Host 'Mensagens do gateway:' -ForegroundColor Red
  Push-Location $pasta
  docker compose logs --tail 40 gateway
  Pop-Location
  Write-Host 'Se aparecer "Access is denied" ao preparar a pasta de dados, libere essa pasta no Docker Desktop' -ForegroundColor Yellow
  Write-Host '(Settings > Resources > File sharing) ou escolha a pasta de dados em outro disco e rode de novo este atalho.' -ForegroundColor Yellow
  $dono = Get-NetTCPConnection -LocalPort 8790 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($dono) {
    $proc = Get-Process -Id $dono.OwningProcess -ErrorAction SilentlyContinue
    $nomeProc = if ($proc) { $proc.ProcessName } else { 'desconhecido' }
    Write-Host ''
    Write-Host ('A porta 8790 continua ocupada por: ' + $nomeProc + ' (id ' + $dono.OwningProcess + ').') -ForegroundColor Red
    Write-Host 'Feche esse programa e use de novo o atalho "FortesDrive - configurar servidor"' -ForegroundColor Red
    Write-Host 'no menu Iniciar.' -ForegroundColor Red
  }
  exit 1
}

# O que ficou rodando, em uma linha por servico: e o primeiro lugar onde se ve
# um container que subiu e caiu (antes isso so aparecia se a instalacao falhasse).
Push-Location $pasta
$estadoServicos = Invoke-DockerComSaida compose ps
Pop-Location
if ($estadoServicos.saida) {
  @($estadoServicos.saida -split "`r?`n" | Where-Object { $_.Trim() }) | ForEach-Object { Write-Host ('  ' + $_) -ForegroundColor DarkGray }
}

# ---------------------------------------------------------------------
#  5/6 Teste de saude + tunel para a internet
# ---------------------------------------------------------------------
Passo '5/6 Conferindo o servidor, o tunel e o inicio automatico'
$versao = ''
$localOk = $false
for ($i = 1; $i -le 30; $i++) {
  try {
    $r = Invoke-RestMethod 'http://localhost:8790/health' -TimeoutSec 10
    if ($r.ok) { $localOk = $true; $versao = $r.version; break }
  } catch { }
  Start-Sleep -Seconds 5
}
if ($localOk) {
  Write-Host ('Gateway ' + $versao + ' respondendo no computador (porta 8790).') -ForegroundColor Green
} else {
  Write-Host '[ERRO] O servidor local nao iniciou. O tunel nao sera tratado como servidor pronto.' -ForegroundColor Red
  Push-Location $pasta
  try { docker compose ps -a; docker compose logs --tail 60 gateway } finally { Pop-Location }
  exit 1
}

# --- O armazenamento grava de verdade? ---------------------------------
# Responder em /health só diz que o gateway está de pé. Aqui o teste é um envio
# real de poucos bytes, assinado do mesmo jeito que o app assina: é isso que
# prova que o arquivo chega ao armazenamento. Cada falha vem com o motivo
# (credencial, cota, Nextcloud iniciando, permissão), e o serviço só é recriado
# quando a causa pode mesmo ser do container.
function Classificar-Falha($status, $texto) {
  # Traduz status + resposta do servidor em um motivo com nome, para a mensagem
  # final dizer o que corrigir em vez de "nao gravou".
  $t = [string]$texto
  if ($status -eq 401 -or $t -match 'Assinatura') { return 'segredo-divergente' }
  if ($status -eq 413) { return 'arquivo-grande' }
  # O gateway devolve o codigo do Nextcloud na resposta ("HTTP 409 — ..."): e ele
  # que diz se o Nextcloud ainda esta instalando ou se recusou a conta.
  if ($t -match 'HTTP 429') { return 'nextcloud-ocupado' }
  if ($t -match 'HTTP (409|423|500|501|502|503|504)') { return 'nextcloud-indisponivel' }
  if ($t -match '\(401\)|\(403\)|credenciais') { return 'webdav-auth' }
  if ($status -eq 507 -or $t -match 'cota|quota') { return 'cota' }
  if ($t -match '\(502\)|\(503\)|\(504\)|iniciando|indispon') { return 'nextcloud-indisponivel' }
  if ($status -eq 500 -and $t -match 'EACCES|EPERM|EROFS|permiss|Access is denied') { return 'pasta-sem-permissao' }
  if ($status -eq 0) { return 'sem-resposta' }
  return 'desconhecida'
}

function Resumir-Detalhe($texto) {
  $t = ([string]$texto -replace '\s+', ' ').Trim()
  if ($t.Length -gt 160) { return $t.Substring(0, 160) + '...' }
  return $t
}

function Testar-Armazenamento {
  $chave = 'u/teste-instalador/' + [guid]::NewGuid().ToString() + '.txt'
  $conteudo = [System.Text.Encoding]::UTF8.GetBytes('teste ' + (Get-Date).ToString('s'))
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $digest = ([System.BitConverter]::ToString($sha.ComputeHash($conteudo))).Replace('-', '').ToLower()
  $expira = [int]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) + 300
  $hmac = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($segredo))
  $alvo = 'put' + "`n" + $chave + "`n" + $expira
  $assinatura = ([System.BitConverter]::ToString($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($alvo)))).Replace('-', '').ToLower()
  $caminho = ($chave.Split('/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
  $url = 'http://127.0.0.1:8790/v1/objects/' + $caminho + '?op=put&expires=' + $expira + '&sig=' + $assinatura
  # Devolve o resultado real: o status e o corpo dizem se o Nextcloud recusou a
  # credencial, se a cota acabou, se ele ainda esta instalando ou se a pasta nao
  # aceita gravacao.
  $resultado = @{ ok = $false; status = 0; causa = 'sem-resposta'; detalhe = '' }
  try {
    $r = Invoke-WebRequest -Uri $url -Method Put -Body $conteudo -ContentType 'text/plain' -Headers @{ 'x-fd-sha256' = $digest } -UseBasicParsing -TimeoutSec 180
    $resultado.status = [int]$r.StatusCode
    $resultado.detalhe = [string]$r.Content
    $resultado.ok = ($r.StatusCode -ge 200 -and $r.StatusCode -lt 300 -and $r.Content -match '"ok"\s*:\s*true')
    if (-not $resultado.ok) { $resultado.causa = Classificar-Falha $resultado.status $resultado.detalhe }
  } catch {
    $resposta = $null
    try { $resposta = $_.Exception.Response } catch { }
    if ($resposta) {
      try { $resultado.status = [int]$resposta.StatusCode } catch { }
      try {
        $fluxo = $resposta.GetResponseStream()
        if ($fluxo) {
          $leitor = New-Object System.IO.StreamReader($fluxo)
          $resultado.detalhe = $leitor.ReadToEnd()
          $leitor.Dispose()
        }
      } catch { }
    }
    $resultado.causa = Classificar-Falha $resultado.status ($resultado.detalhe + ' ' + $_.Exception.Message)
  }
  return $resultado
}

function Explicar-Falha($resultado) {
  Write-Host ('  motivo: ' + $resultado.causa + ' (HTTP ' + $resultado.status + ')') -ForegroundColor Yellow
  if ($resultado.detalhe) { Write-Host ('  resposta do servidor: ' + (Resumir-Detalhe $resultado.detalhe)) -ForegroundColor DarkGray }
  switch ($resultado.causa) {
    'webdav-auth' {
      Write-Host '  O gateway falou com o Nextcloud, mas a conta foi recusada (401/403).' -ForegroundColor Yellow
      Write-Host ('  No .env do servidor, NEXTCLOUD_USER=' + $usuarioNextcloud + ' precisa ser a mesma conta de')
      Write-Host '  NEXTCLOUD_ADMIN_USER, e NEXTCLOUD_APP_PASSWORD a senha dela. Se a conta do Nextcloud'
      Write-Host '  foi criada com outra senha, apague SOMENTE as linhas NEXTCLOUD_* do .env e rode este'
      Write-Host '  atalho de novo: seus arquivos e o banco continuam onde estao.'
    }
    'cota' {
      Write-Host '  O Nextcloud recusou por cota (507): a conta ja usou todo o espaco reservado.' -ForegroundColor Yellow
      Write-Host '  Libere espaco na interface do Nextcloud (ou aumente a cota da conta) e rode este atalho de novo.'
    }
    'nextcloud-indisponivel' {
      Write-Host '  O gateway respondeu, mas o Nextcloud nao entregou a gravacao.' -ForegroundColor Yellow
      Write-Host '  Rode: docker compose logs nextcloud   (na pasta do servidor) para ver o que ele informou.'
      Write-Host '  Na primeira subida isso e normal por alguns minutos: ele cria o banco e a conta.'
      Write-Host '  Se passar de 15 minutos, rode: docker compose restart nextcloud-db nextcloud'
    }
    'nextcloud-ocupado' {
      Write-Host '  O Nextcloud limitou as tentativas (HTTP 429): a protecao contra forca bruta entrou' -ForegroundColor Yellow
      Write-Host '  em acao, normalmente porque as credenciais ainda nao estavam prontas na primeira subida.'
      Write-Host '  Espere alguns minutos e rode este atalho de novo. Se continuar, rode:'
      Write-Host '  docker compose exec -u www-data nextcloud php occ security:bruteforce:reset <seu IP>'
    }
    'pasta-sem-permissao' {
      Write-Host ('  A pasta de dados (' + $pastaDados + ') nao aceitou gravacao.') -ForegroundColor Yellow
      Write-Host '  Confira se o disco esta ligado e compartilhado no Docker Desktop (Settings > Resources > File sharing).'
    }
    'segredo-divergente' {
      Write-Host '  O gateway recusou o pedido assinado: o segredo do .env nao e o que o container recebeu.' -ForegroundColor Yellow
      Write-Host '  Rode este atalho de novo (ele reaproveita o .env) e depois copie o "Segredo do servidor"'
      Write-Host '  mostrado no fim para o segredo STORAGE_SIGNING_SECRET do app.'
    }
    'sem-resposta' {
      Write-Host '  O gateway nao respondeu ao envio de teste.' -ForegroundColor Yellow
      Write-Host '  Rode: docker compose ps -a   e   docker compose logs --tail 60 gateway'
    }
    default {
      Write-Host '  O servidor recusou o envio de teste. Veja as mensagens do gateway abaixo.' -ForegroundColor Yellow
    }
  }
}

# O que o proprio gateway informa sobre o armazenamento (backend e motivo).
function Ler-EstadoArmazenamento {
  try {
    $r = Invoke-RestMethod 'http://127.0.0.1:8790/health' -TimeoutSec 10
    if ($r.storage) { return ([string]$r.storage.backend + ' / ' + [string]$r.storage.reason) }
  } catch { }
  return 'sem informacao'
}

# Estado do container do Nextcloud e a ultima mensagem dele, em uma linha.
# Na primeira subida o gateway responde "nextcloud-unreachable" so porque o
# Nextcloud ainda esta copiando o programa para a pasta de dados — no Windows,
# com os arquivos na pasta escolhida, isso passa de 10 minutos. Ver a mensagem
# do proprio container e o que distingue "esta instalando" de "travou".
function Estado-Nextcloud {
  Push-Location $pasta
  try {
    $consulta = Invoke-DockerComSaida compose ps --format '{{.State}}' nextcloud
    $registro = Invoke-DockerComSaida compose logs --tail 1 nextcloud
  } finally { Pop-Location }
  # Sem resposta do Docker o estado e "desconhecido", nunca "parado": recriar um
  # container que so esta copiando arquivos seria pior do que esperar.
  $estado = (@($consulta.saida -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1) -join '').Trim()
  if (-not $estado) { $estado = 'desconhecido' }
  $mensagem = (@($registro.saida -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) -join '').Trim()
  $mensagem = ($mensagem -replace '\s+', ' ')
  if ($mensagem.Length -gt 90) { $mensagem = $mensagem.Substring(0, 90) + '...' }
  if (-not $mensagem) { return $estado }
  return ($estado + ' | ' + $mensagem)
}

$armazenaOk = $false
$ultimoTeste = $null
$recriado = $false
$recriouNextcloud = $false
if ($localOk) {
  # Na primeira subida o Nextcloud instala o proprio banco e cria a conta, e em
  # um computador comum isso passa de 4 minutos. O teste se repete com paciencia
  # e mostra o motivo de cada tentativa — antes, qualquer falha aparecia como a
  # mesma frase generica e nao dizia o que corrigir.
  Write-Host 'Conferindo o armazenamento com um envio de teste real (na primeira vez o Nextcloud leva alguns minutos)...'
  Write-Host 'A cada 30s aparece o estado do Nextcloud: enquanto ele copia os arquivos, o gateway responde "unreachable" — isso e instalacao, nao falha.' -ForegroundColor DarkGray
  for ($i = 1; $i -le 360; $i++) {
    $teste = Testar-Armazenamento
    if ($teste.ok) { $armazenaOk = $true; break }
    $ultimoTeste = $teste

    # Falhas que reiniciar servico nao resolvem: para e explica o que fazer.
    if (@('webdav-auth', 'cota', 'pasta-sem-permissao', 'segredo-divergente', 'arquivo-grande') -contains $teste.causa) { break }

    # Uma unica recriacao, e so quando a causa pode mesmo ser do container.
    if (-not $recriado -and $i -eq 24 -and @('sem-resposta', 'nextcloud-indisponivel', 'desconhecida') -contains $teste.causa) {
      Write-Host '  O gateway nao gravou: recriando o servico uma vez...' -ForegroundColor Yellow
      Push-Location $pasta
      Invoke-DockerSilencioso compose up -d --force-recreate gateway | Out-Null
      Invoke-DockerSilencioso compose up -d | Out-Null
      Pop-Location
      $recriado = $true
      Start-Sleep -Seconds 8
      continue
    }

    if ($i -eq 1 -or $i % 6 -eq 0) {
      Write-Host ('  aguardando o armazenamento... (' + ($i * 5) + 's) ' + $teste.causa + ' | ' + (Ler-EstadoArmazenamento))
      $estadoNextcloud = Estado-Nextcloud
      Write-Host ('    Nextcloud: ' + $estadoNextcloud) -ForegroundColor DarkGray
      # Container que nao esta rodando nao vai responder nunca: recria uma vez e
      # mostra as mensagens dele, em vez de esperar meia hora por nada.
      if (-not $recriouNextcloud -and $estadoNextcloud -match '^(exited|created|dead|paused)\b') {
        $recriouNextcloud = $true
        Write-Host '  O container do Nextcloud nao esta rodando: recriando e mostrando as mensagens...' -ForegroundColor Yellow
        Push-Location $pasta
        try {
          Invoke-DockerSilencioso compose up -d --force-recreate nextcloud | Out-Null
          $mensagensNc = Invoke-DockerComSaida compose logs --tail 25 nextcloud
          if ($mensagensNc.saida) {
            @($mensagensNc.saida -split "`r?`n" | Where-Object { $_.Trim() }) | ForEach-Object { Write-Host ('    ' + $_) -ForegroundColor DarkGray }
          }
        } finally { Pop-Location }
      }
    }
    Start-Sleep -Seconds 5
  }
  if ($armazenaOk) {
    Write-Host 'Armazenamento respondendo: um arquivo de teste foi gravado e conferido.' -ForegroundColor Green
  } else {
    Write-Host '[ERRO] O armazenamento nao gravou.' -ForegroundColor Red
    if ($ultimoTeste) { Explicar-Falha $ultimoTeste }
    Write-Host '  Se o Nextcloud ainda estava copiando os arquivos, rode este atalho de novo:' -ForegroundColor Yellow
    Write-Host '  ele continua de onde parou, sem apagar nada e sem trocar o segredo nem o .env.' -ForegroundColor Yellow
    Write-Host 'Estado dos servicos:' -ForegroundColor Red
    Push-Location $pasta
    docker compose ps -a
    Write-Host 'Mensagens do gateway:' -ForegroundColor Red
    docker compose logs --tail 60 gateway
    Write-Host 'Mensagens do Nextcloud:' -ForegroundColor Red
    docker compose logs --tail 40 nextcloud
    Pop-Location
  }
}

$arquivoHost = Join-Path $pasta 'cloudflare-hostname.txt'
$arquivoTokenCf = Join-Path $pasta 'cloudflared-token.txt'

# O Public Hostname e um nome DNS puro: sem esquema, sem caminho e sem barra no
# fim. Um valor colado com "https://" ou com o endereco do app (base44.app) nao
# aponta para o tunel do dono, e todo envio falharia com ele guardado.
# ATENCAO: $host e uma variavel automatica do PowerShell (o computador) e nao
# aceita ser gravada. Usar $host aqui encerrava a instalacao logo depois do
# teste de armazenamento, com "Nao e possivel substituir a variavel Host porque
# ela e somente leitura". A variavel do endereco publico chama-se $nomeHost.
function Limpar-HostPublico($valor) {
  if (-not $valor) { return '' }
  $nomeHost = ([string]$valor).Trim().Trim('"')
  $nomeHost = $nomeHost -replace '^\s*[A-Za-z][A-Za-z0-9+.-]*://', ''
  $nomeHost = $nomeHost -replace '/.*$', ''
  return $nomeHost.Trim().TrimEnd('.').ToLower()
}

function Problema-HostPublico($nomeHost) {
  if (-not $nomeHost) { return 'Informe o endereco publico do tunnel (o Public Hostname).' }
  if ($nomeHost -match '(^|\.)n[g]rok(-free)?\.(dev|io|app)$') {
    return ('Este e um endereco de tunel antigo, que o FortesDrive nao usa mais. O servidor usa o Cloudflare Tunnel com o hostname fixo ' + $dominioPadrao + '.')
  }
  if ($nomeHost -match '(^|\.)base44\.app$') {
    return 'Este e o endereco do proprio app FortesDrive, nao o do seu servidor. Crie o Public Hostname num dominio que esteja na sua conta Cloudflare.'
  }
  if ($nomeHost -notmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') {
    return 'Endereco invalido: informe apenas o nome do host, sem esquema, sem caminho e sem barra no final (ex.: drive.seudominio.com).'
  }
  return ''
}

# Endereco publico do tunel: o Public Hostname configurado no painel da
# Cloudflare para este tunnel (por exemplo drive.seudominio.com).
$hostPublico = Limpar-HostPublico ([string]$env:FD_HOSTNAME)
if (-not $hostPublico -and (Test-Path -LiteralPath $arquivoHost)) { $hostPublico = Limpar-HostPublico (Ler-TextoUtf8 $arquivoHost) }
if (-not $hostPublico -and $dominioPadrao) { $hostPublico = Limpar-HostPublico $dominioPadrao }

# Endereco guardado que nao serve mais (tunel antigo, o dominio do app ou algo
# que nao e um nome DNS) e trocado pelo hostname fixo, com o motivo na tela: o
# tunel volta a publicar no endereco certo em vez de subir num endereco que o
# app nao consegue usar.
if ($hostPublico) {
  $problemaHost = Problema-HostPublico $hostPublico
  if ($problemaHost) {
    Write-Host ('[AVISO] O endereco guardado (' + $hostPublico + ') nao serve.') -ForegroundColor Yellow
    Write-Host ('  ' + $problemaHost) -ForegroundColor Yellow
    $hostPublico = Limpar-HostPublico $dominioPadrao
    Write-Host ('  Usando o hostname fixo: ' + $hostPublico) -ForegroundColor Green
  }
}

# O tunel do Cloudflare roda como servico do Docker Compose (servico
# "cloudflared"): nada e instalado no Windows e nada roda fora do container. O
# destino e http://gateway:8790, o nome do servico do gateway na rede do
# Compose — dentro do container, "localhost" e o proprio container do tunel, e
# era isso que respondia 502 no endereco publico.
$servicoTunel = 'cloudflared'
$destinoTunel = 'http://gateway:8790'

# O token do tunnel e pessoal: fica ligado a conta Cloudflare de quem criou o
# tunel e por isso nunca vem dentro do instalador. Ele e pedido UMA vez aqui
# (digitacao oculta), guardado em cloudflared-token.txt e copiado para o .env
# como CLOUDFLARE_TUNNEL_TOKEN, que e a variavel lida pelo servico do Docker.
$tokenTunel = ''
if (Test-Path -LiteralPath $arquivoTokenCf) { $tokenTunel = (Ler-TextoUtf8 $arquivoTokenCf).Trim() }

# Acrescenta ou troca uma linha do .env sem tocar nas outras: o resto do arquivo
# e relido e regravado como esta, para nenhum segredo se perder.
function Definir-VariavelEnv($nome, $valor) {
  $restantes = @((Ler-TextoUtf8 $envFile) -split "\r?\n" | Where-Object { $_ -ne '' -and $_ -notmatch ('^\s*' + [regex]::Escape($nome) + '\s*=') })
  Gravar $envFile ((@($nome + '=' + $valor) + $restantes) -join "`r`n")
}

# As funcoes de provisionamento (Provisionar-Servidor e Ler-CodigoInstalacao)
# ficam no topo do script: a conferencia da Cloudflare acontece ANTES de os
# servicos subirem, para nenhum servico em producao ser reiniciado por causa de
# uma configuracao incompleta.

function Registrar-TokenCloudflare {
  Write-Host ''
  Write-Host 'O tunel precisa do token do tunnel da SUA conta Cloudflare (o plano gratuito serve).' -ForegroundColor Cyan
  Write-Host 'No painel: Zero Trust > Networks > Tunnels > Create a tunnel > Cloudflared.'
  Write-Host 'Copie o token do comando mostrado e adicione um Public Hostname apontando para'
  Write-Host ($destinoTunel + ' (o gateway dentro do Docker). A digitacao fica oculta e o token nao aparece no resumo final.')
  Write-Host ''
  try { Start-Process 'https://one.dash.cloudflare.com/' } catch { }
  $oculto = Read-Host 'Token do tunnel Cloudflare (Enter vazio = tunel temporario, sem conta)' -AsSecureString
  $ponteiro = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($oculto)
  try { $digitado = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ponteiro) }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ponteiro) }
  return $digitado
}

# O codigo de instalacao vem do parametro, do arquivo deixado por uma execucao
# anterior ou e pedido agora. Ele sempre vale mais que o token guardado: e o app
# que cria o tunel desta instalacao, com o endereco certo. Assim, rodar o
# instalador de novo com um codigo novo nao fica preso a um endereco antigo.
$codigoInstalacao = Ler-CodigoInstalacao
if (-not $script:tunelOk) {
  # A conferencia da Cloudflare reprovou: nesta rodada o tunel nao muda.
} elseif (-not $codigoInstalacao -and -not $tokenTunel) {
  # (so pergunta o codigo quando a Cloudflare passou na conferencia)
  Write-Host ''
  Write-Host 'Codigo de instalacao do servidor (pagina Armazenamento do app).' -ForegroundColor Cyan
  Write-Host 'Com ele o tunel, o endereco publico e o segredo sao criados sozinhos.'
  Write-Host 'Enter vazio = configurar o tunel manualmente (como antes).'
  $codigoInstalacao = ([string](Read-Host 'Codigo de instalacao (8 caracteres)')).Trim()
}

if ($codigoInstalacao) {
  Write-Host ''
  Write-Host 'Preparando o tunel e o endereco publico pelo app...' -ForegroundColor Cyan
  $provisao = Provisionar-Servidor $codigoInstalacao 'provision'
  if ($provisao.ok) {
    $tokenTunel = $provisao.token
    $hostPublico = Limpar-HostPublico $provisao.hostname
    $script:servidorProvisionado = $true
    # O codigo vale uma vez: apagado o arquivo, uma nova execucao sem codigo novo
    # mantem o tunel que ja funciona em vez de tentar usar o codigo ja usado.
    Remove-Item -LiteralPath (Join-Path $pasta 'codigo-instalacao.txt') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $env:APPDATA 'FortesDrive\codigo-instalacao.txt') -ErrorAction SilentlyContinue
    Write-Host ('Servidor criado pelo app em https://' + $hostPublico) -ForegroundColor Green
  } else {
    Write-Host ('[AVISO] ' + $provisao.mensagem) -ForegroundColor Yellow
    if ($tokenTunel) {
      Write-Host 'Mantendo o tunel que ja estava configurado neste computador.' -ForegroundColor Yellow
    } else {
      Write-Host 'Seguindo com a configuracao manual do tunel.' -ForegroundColor Yellow
      $tokenTunel = Registrar-TokenCloudflare
    }
  }
} elseif (-not $tokenTunel -and $script:tunelOk) {
  $tokenTunel = Registrar-TokenCloudflare
}
if ($tokenTunel) {
  Gravar $arquivoTokenCf $tokenTunel
  Write-Host ('Token do tunnel guardado em ' + $arquivoTokenCf) -ForegroundColor Green
  if (-not $hostPublico) {
    Write-Host ''
    Write-Host 'Informe o endereco publico do tunnel (Public Hostname no painel da Cloudflare).' -ForegroundColor Cyan
    Write-Host ('E o endereco que voce criou em "Add published application", apontando para ' + $destinoTunel + '.')
    Write-Host 'Digite apenas o nome do host (ex.: drive.seudominio.com).'
    for ($tentativa = 1; $tentativa -le 5; $tentativa++) {
      $digitado = Limpar-HostPublico (Read-Host 'Endereco publico (ex.: drive.seudominio.com)')
      if (-not $digitado) { break }
      $problemaHost = Problema-HostPublico $digitado
      if (-not $problemaHost) { $hostPublico = $digitado; break }
      Write-Host ('  ' + $problemaHost) -ForegroundColor Yellow
    }
  }
  if ($hostPublico) {
    Gravar $arquivoHost $hostPublico
    Write-Host ('Endereco publico guardado para as proximas subidas: https://' + $hostPublico + '  [fixo]') -ForegroundColor Green
  } else {
    Write-Host 'Sem um endereco publico valido o tunel nao sobe agora: rode de novo este atalho e informe o Public Hostname.' -ForegroundColor Yellow
  }
}

# O arquivo abrir-tunel.cmd sobe o tunel do Docker e acompanha as mensagens dele
# com dois cliques, para quando precisar reiniciar so o tunel.
$arquivoTunel = Join-Path $pasta 'abrir-tunel.cmd'
if ($tokenTunel) {
  # O atalho mostra o endereco guardado; sem ele, diz que quem define o
  # endereco e o Public Hostname no painel (nunca inventa um endereco).
  $linhaHost = 'echo Endereco publico: nao informado (quem define e o Public Hostname no painel)'
  if ($hostPublico) { $linhaHost = 'echo Endereco publico: https://' + $hostPublico }
  Gravar $arquivoTunel ((@(
    '@echo off',
    'title FortesDrive - tunel do servidor (Docker)',
    'cd /d "%~dp0"',
    $linhaHost,
    'echo Deixe esta janela aberta para acompanhar o tunel.',
    'echo.',
    'docker compose --profile tunnel up -d --no-deps ' + $servicoTunel,
    'docker compose logs -f ' + $servicoTunel
  )) -join "`r`n")
}

# Quem responde no endereco publico e o gateway do FortesDrive? So conta como
# validado quando a resposta e o proprio JSON do gateway ({"ok":true,...,"version":"..."}):
# uma pagina de erro, um 404 do tunel ou outro servico no mesmo endereco nao valem.
function Testar-GatewayPublico($url) {
  $r = @{ ok = $false; versao = ''; status = 0; detalhe = '' }
  try {
    $resposta = Invoke-WebRequest ($url + '/health') -TimeoutSec 15 -UseBasicParsing
    $r.status = [int]$resposta.StatusCode
    $r.detalhe = [string]$resposta.Content
    if ($resposta.Content -match '"ok"\s*:\s*true') {
      $m = [regex]::Match($resposta.Content, '"version"\s*:\s*"([^"]+)"')
      if ($m.Success) { $r.versao = $m.Groups[1].Value }
      $r.ok = $true
    }
  } catch {
    try { $r.status = [int]$_.Exception.Response.StatusCode } catch { }
    if (-not $r.status) { $r.detalhe = $_.Exception.Message }
  }
  return $r
}

$publicoOk = $false
$urlPublica = if ($hostPublico) { 'https://' + $hostPublico } else { '' }

if ($tokenTunel -and $hostPublico) {
  # O token vira variavel do .env: e por ela que o servico do Docker sabe qual
  # tunel atender. As outras linhas do .env sao mantidas como estao.
  Definir-VariavelEnv 'CLOUDFLARE_TUNNEL_TOKEN' $tokenTunel
  # Um conector antigo aberto no Windows disputaria o mesmo tunel com o do
  # Docker — e ele nao resolve "gateway", por isso responde 502. Encerra antes.
  Get-Process cloudflared -ErrorAction SilentlyContinue | Stop-Process -Force
  Write-Host ('Subindo o tunel dentro do Docker (' + $destinoTunel + ' -> ' + $hostPublico + ') ...')
  Push-Location $pasta
  $codigoTunel = Invoke-DockerSilencioso compose --profile tunnel up -d --no-deps $servicoTunel
  Pop-Location
  if ($codigoTunel -ne 0) {
    Write-Host '[AVISO] Nao consegui subir o servico do tunel no Docker.' -ForegroundColor Yellow
    Write-Host ('  Na pasta ' + $pasta + ', rode: docker compose --profile tunnel up -d ' + $servicoTunel) -ForegroundColor Yellow
    Write-Host ('  e veja as mensagens com: docker compose logs --tail 40 ' + $servicoTunel) -ForegroundColor Yellow
  }

  # O comando aceitar o pedido nao quer dizer que o conector ficou ligado. Um
  # container do tunel que sobe sem a credencial no .env encerra na hora e o
  # endereco publico passa a responder 1033 — o tunel existe, mas sem conector
  # nenhum. Por isso o container e conferido, recriado uma vez quando preciso, e
  # as mensagens dele aparecem aqui em vez de virar um erro generico depois.
  $tunelRodando = $false
  if ($codigoTunel -eq 0) {
    Push-Location $pasta
    try {
      $servicos = @(& docker compose ps --services --filter 'status=running' 2>$null)
      $tunelRodando = ($servicos -contains $servicoTunel)
      if (-not $tunelRodando) {
        Write-Host 'O conector do tunel nao ficou rodando: recriando o servico...' -ForegroundColor Yellow
        Invoke-DockerSilencioso compose --profile tunnel up -d --force-recreate --no-deps $servicoTunel | Out-Null
        $servicos = @(& docker compose ps --services --filter 'status=running' 2>$null)
        $tunelRodando = ($servicos -contains $servicoTunel)
      }
    } finally { Pop-Location }
    if (-not $tunelRodando) {
      Write-Host '[AVISO] O container do tunel nao esta rodando. Ultimas mensagens dele:' -ForegroundColor Yellow
      Push-Location $pasta
      try { & docker compose logs --tail 30 $servicoTunel 2>&1 | ForEach-Object { Write-Host ('  ' + $_) -ForegroundColor DarkGray } }
      finally { Pop-Location }
    }
  }
  $ultimoPublico = $null
  $voltas = if ($codigoTunel -eq 0) { 24 } else { 0 }
  for ($i = 1; $i -le $voltas; $i++) {
    Start-Sleep -Seconds 5
    $ultimoPublico = Testar-GatewayPublico $urlPublica
    if ($ultimoPublico.ok) { $publicoOk = $true; break }
  }
  if ($publicoOk) {
    Write-Host ('Endereco publico validado: ' + $urlPublica + ' responde o gateway ' + $ultimoPublico.versao) -ForegroundColor Green
  } else {
    Write-Host '[AVISO] O endereco publico nao entregou o gateway do FortesDrive.' -ForegroundColor Yellow
    $st = 0
    if ($ultimoPublico) { $st = $ultimoPublico.status }
    if ($st -eq 404) {
      Write-Host ('  O endereco respondeu 404 em /health: o Public Hostname "' + $hostPublico + '" nao chega ao gateway.')
      Write-Host '  No painel da Cloudflare (Zero Trust > Networks > Tunnels), confira se o Public Hostname'
      Write-Host ('  aponta para ' + $destinoTunel + ' e se o tunnel aparece como Healthy.')
    } elseif ($st -ge 500) {
      Write-Host '  A borda do Cloudflare respondeu no lugar do servidor (502/530/1033): o tunnel existe,'
      Write-Host '  mas o conector nao entrega o gateway. Confira se o Public Hostname aponta para'
      Write-Host ('  ' + $destinoTunel + ' — com "localhost" ali responde 502, porque dentro do container')
      Write-Host '  "localhost" e o proprio container do tunel. Para reaplicar o destino, use o botao'
      Write-Host '  "Corrigir tunel" na pagina Armazenamento do app.'
      # O conector pode estar rodando e ainda assim nao aparecer na Cloudflare
      # (token de outro tunel, por exemplo). As mensagens dele dizem qual e.
      if ($tunelRodando) {
        Write-Host '  Ultimas mensagens do conector:' -ForegroundColor Yellow
        Push-Location $pasta
        try { & docker compose logs --tail 20 $servicoTunel 2>&1 | ForEach-Object { Write-Host ('  ' + $_) -ForegroundColor DarkGray } }
        finally { Pop-Location }
      }
    } else {
      Write-Host '  No painel da Cloudflare, confira o Public Hostname do tunnel: ele precisa apontar para'
      Write-Host ('  ' + $destinoTunel + ', e o tunnel precisa aparecer como Healthy.')
    }
    Write-Host '  Nao informe este endereco no app (STORAGE_SERVER_URL) enquanto ele nao responder o gateway.' -ForegroundColor Yellow
  }
} elseif ($tokenTunel) {
  Write-Host 'Sem um endereco publico valido o tunel nao sobe agora: rode de novo este atalho e informe o Public Hostname.' -ForegroundColor Yellow
} elseif (-not $script:tunelOk) {
  Write-Host 'TUNEL DA INTERNET: pendente (a Cloudflare precisa ser corrigida no app antes).' -ForegroundColor Yellow
} else {
  Write-Host ''
  Write-Host 'TUNEL DA INTERNET: pendente' -ForegroundColor Yellow
  Write-Host '  O tunel roda no Docker, mas precisa do token do tunnel da sua conta Cloudflare.'
  Write-Host '  1) No app, em Armazenamento, clique em "Gerar codigo de instalacao".'
  Write-Host '  2) Rode de novo este atalho e digite o codigo: o app cria o tunel, o endereco'
  Write-Host '     publico e o DNS sozinho, sem abrir o painel da Cloudflare.'
  Write-Host '  Alternativa manual: em Zero Trust > Networks > Tunnels crie um tunnel "Cloudflared",'
  Write-Host ('  copie o token e, no Public Hostname, use ' + $destinoTunel + ' como destino')
  Write-Host '  (e o nome do servico dentro do Docker; "localhost" ali responde 502).'
}

# ---------------------------------------------------------------------
#  Inicio automatico com o Windows
# ---------------------------------------------------------------------
# Duas coisas deixam o servidor pronto sem ninguem abrir nada: o Docker Desktop
# configurado para subir sozinho e a tarefa agendada que garante os servicos
# (gateway) e abre o tunel escondido. A tarefa tem dois gatilhos: ao
# ligar o Windows e a cada entrada na sessao. O Docker Desktop depende de uma
# sessao do Windows, entao quando o computador liga sem ninguem entrar, tudo sobe
# na primeira entrada (StartWhenAvailable). Nada e apagado pela tarefa. Cada
# execucao deixa uma linha em iniciar-servidor.log, na pasta do servidor — e ali
# que se descobre o que faltou quando algo nao sobe junto com o Windows.
$scriptInicio = Join-Path $pasta 'iniciar-servidor.ps1'
Gravar $scriptInicio @'
<#
  FortesDrive - subida automatica do servidor de armazenamento.

  Rodado pela tarefa agendada "FortesDrive - servidor de armazenamento" ao ligar
  o Windows e a cada entrada na sessao: sobe o Docker, garante os servicos
  (gateway) e abre o tunel Cloudflare guardado em cloudflared-token.txt. Nada aqui
  apaga dados e
  nenhum segredo e escrito: o .env existente e usado como esta.

  Para conferir depois: iniciar-servidor.log, nesta mesma pasta.
#>
$ErrorActionPreference = 'Continue'
$pasta = $PSScriptRoot
$log = Join-Path $pasta 'iniciar-servidor.log'

function Anotar($texto) {
  Add-Content -LiteralPath $log -Value ((Get-Date).ToString('s') + '  ' + $texto) -Encoding UTF8
}

Anotar '--- Windows ligado / entrada na sessao: subindo o servidor ---'

# 1) Docker no ar (abre o Docker Desktop quando preciso e espera ate 3 minutos).
$dockerOk = $false
for ($i = 1; $i -le 36; $i++) {
  & docker info 2>&1 | Out-Null
  if ($LASTEXITCODE -eq 0) { $dockerOk = $true; break }
  if ($i -eq 1) {
    $atalho = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
    if (Test-Path $atalho) { Start-Process $atalho; Anotar 'Docker Desktop foi aberto.' }
  }
  Start-Sleep -Seconds 5
}

# 2) Servicos do servidor (os containers voltam sozinhos; isto garante).
if ($dockerOk) {
  Anotar 'Docker respondendo.'
  Push-Location $pasta
  & docker compose up -d 2>&1 | Out-Null
  $subiu = ($LASTEXITCODE -eq 0)
  if ($subiu) {
    Anotar 'Inicializacao solicitada; verificando o gateway.'
    # "Subiu" nao garante que o servico esta rodando: se ele tiver parado
    # (disco, permissao, reinicio do Docker), nada e gravado. Aqui ele e
    # recriado quando nao estiver entre os servicos em execucao.
    $rodando = @(& docker compose ps --services --filter 'status=running' 2>$null)
    if ($rodando -notcontains 'gateway') {
      Anotar 'O gateway nao estava rodando: recriando.'
      & docker compose up -d --force-recreate gateway 2>&1 | Out-Null
    }
  }
  else { Anotar 'docker compose up falhou: veja docker compose logs gateway.' }
  Pop-Location
} else {
  Anotar 'O Docker nao ficou pronto a tempo; servidor indisponivel.'
}

$localOk = $false
if ($dockerOk) {
  for ($i = 1; $i -le 24; $i++) {
    try {
      $health = Invoke-RestMethod 'http://127.0.0.1:8790/health' -TimeoutSec 5
      if ($health.ok) { $localOk = $true; break }
    } catch { }
    Start-Sleep -Seconds 5
  }
}
if ($localOk) {
  Anotar 'Gateway confirmado na porta 8790.'
} else {
  # O tunel NAO depende do gateway estar pronto para se conectar: ele liga na
  # Cloudflare e passa a entregar o endereco publico assim que o gateway
  # responder. Sair aqui deixava o endereco respondendo 1033 (tunel sem
  # conector) depois de um reinicio em que o Docker demorou a subir.
  Anotar 'Gateway ainda sem resposta na porta 8790: o tunel vai subir assim mesmo.'
}

# 3) Tunel para a internet: o servico "cloudflared" do Docker Compose, que fala
#    com o gateway por http://gateway:8790 dentro da rede do proprio Compose.
$arquivoHost = Join-Path $pasta 'cloudflare-hostname.txt'
$arquivoToken = Join-Path $pasta 'cloudflared-token.txt'
$hostPublico = if (Test-Path $arquivoHost) { (Get-Content -Raw -LiteralPath $arquivoHost).Trim() } else { '' }
$tokenTunel = if (Test-Path $arquivoToken) { (Get-Content -Raw -LiteralPath $arquivoToken).Trim() } else { '' }

if (-not $tokenTunel) {
  Anotar 'Token do tunnel Cloudflare nao configurado: tunel nao iniciado.'
} elseif ($dockerOk) {
  # O container do tunel le a credencial de CLOUDFLARE_TUNNEL_TOKEN no .env.
  # Sem essa linha ele sobe sem token, encerra na hora e o endereco publico
  # passa a responder 1033 (tunel existe, sem conector). O .env e alinhado com
  # o token guardado antes de subir, e depois o container e conferido de fato.
  $arquivoEnv = Join-Path $pasta '.env'
  $textoEnv = if (Test-Path $arquivoEnv) { [IO.File]::ReadAllText($arquivoEnv, [Text.Encoding]::UTF8) } else { '' }
  $linhasEnv = @($textoEnv -split "\r?\n" | Where-Object { $_.Trim() -ne '' -and $_ -notmatch '^\s*CLOUDFLARE_TUNNEL_TOKEN\s*=' })
  $novoEnv = (@('CLOUDFLARE_TUNNEL_TOKEN=' + $tokenTunel) + $linhasEnv) -join "`r`n"
  if (($novoEnv + "`r`n") -ne $textoEnv) {
    [IO.File]::WriteAllText($arquivoEnv, $novoEnv + "`r`n", (New-Object Text.UTF8Encoding($false)))
    Anotar 'Token do tunel gravado no .env.'
  }
  Push-Location $pasta
  try {
    & docker compose --profile tunnel up -d --no-deps cloudflared 2>&1 | Out-Null
    $tunelOk = ($LASTEXITCODE -eq 0)
    $servicos = @(& docker compose ps --services --filter 'status=running' 2>$null)
    if ($tunelOk -and ($servicos -notcontains 'cloudflared')) {
      Anotar 'O conector do tunel nao ficou rodando: recriando.'
      & docker compose --profile tunnel up -d --force-recreate --no-deps cloudflared 2>&1 | Out-Null
      $servicos = @(& docker compose ps --services --filter 'status=running' 2>$null)
    }
    if ($servicos -contains 'cloudflared') {
      Anotar ('Tunel garantido no Docker: https://' + $hostPublico + ' -> http://gateway:8790')
    } else {
      Anotar 'O conector do tunel nao esta rodando. Ultimas mensagens dele:'
      & docker compose logs --tail 30 cloudflared 2>&1 | ForEach-Object { Anotar ('  ' + $_) }
    }
  } finally { Pop-Location }
} else {
  Anotar 'O Docker nao ficou pronto a tempo; tunel nao iniciado.'
}
'@

# O Docker Desktop precisa subir sozinho: sem ele a tarefa agendada nao teria o
# que iniciar, e o servidor nao voltaria depois de reiniciar o Windows. As
# opcoes ficam no arquivo de configuracao do proprio Docker; as outras chaves sao
# mantidas como estao e uma copia de seguranca fica guardada ao lado.
function Habilitar-DockerNoInicio($dados) {
  $arquivo = Join-Path $env:APPDATA 'Docker\settings-store.json'
  if (-not (Test-Path $arquivo)) { $arquivo = Join-Path $env:APPDATA 'Docker\settings.json' }
  if (-not (Test-Path $arquivo)) {
    # O arquivo de configuracao nasce no primeiro inicio do Docker Desktop.
    Abrir-DockerDesktop | Out-Null
    for ($i = 1; $i -le 36; $i++) {
      Start-Sleep -Seconds 5
      if (Test-Path (Join-Path $env:APPDATA 'Docker\settings-store.json')) {
        $arquivo = Join-Path $env:APPDATA 'Docker\settings-store.json'
        break
      }
      if (Test-Path (Join-Path $env:APPDATA 'Docker\settings.json')) {
        $arquivo = Join-Path $env:APPDATA 'Docker\settings.json'
        break
      }
    }
  }
  if (-not (Test-Path $arquivo)) {
    Write-Host '[AVISO] O Docker Desktop ainda nao gravou as configuracoes dele.' -ForegroundColor Yellow
    Write-Host 'Abra o Docker Desktop, entre em Settings > General, marque para ele subir' -ForegroundColor Yellow
    Write-Host 'com o Windows e rode este atalho de novo.' -ForegroundColor Yellow
    return
  }

  # Le como JSON e regrava o objeto inteiro: assim nenhuma opcao do usuario se
  # perde e a chave de subida automatica fica no lugar certo.
  $config = $null
  try { $config = (Ler-TextoUtf8 $arquivo) | ConvertFrom-Json } catch { $config = $null }
  if (-not $config) {
    Write-Host '[AVISO] Nao consegui ler as configuracoes do Docker Desktop.' -ForegroundColor Yellow
    return
  }

  $mudou = $false
  if ($config.PSObject.Properties.Name -contains 'AutoStart') {
    if (-not $config.AutoStart) { $config.AutoStart = $true; $mudou = $true }
  } elseif ($config.PSObject.Properties.Name -contains 'autoStart') {
    if (-not $config.autoStart) { $config.autoStart = $true; $mudou = $true }
  } else {
    $config | Add-Member -NotePropertyName 'autoStart' -NotePropertyValue $true -Force
    $mudou = $true
  }

  # Instalacoes que ainda usam compartilhamento de pastas precisam do disco dos
  # dados liberado; no WSL 2 isso ja e automatico e a chave nem existe.
  if ($dados -and ($config.PSObject.Properties.Name -contains 'filesharingDirectories')) {
    $raizDisco = Split-Path -Qualifier $dados
    if ($raizDisco -and (@($config.filesharingDirectories) -notcontains $raizDisco)) {
      $config.filesharingDirectories = @($config.filesharingDirectories) + $raizDisco
      $mudou = $true
      Write-Host ('Disco dos dados liberado para o Docker: ' + $raizDisco + '\') -ForegroundColor Green
    }
  }

  if (-not $mudou) {
    Write-Host 'O Docker Desktop ja estava configurado para subir sozinho.' -ForegroundColor Green
    return
  }
  Copy-Item -LiteralPath $arquivo -Destination ($arquivo + '.fortesdrive.bak') -Force
  Gravar $arquivo ($config | ConvertTo-Json -Depth 12)
  Write-Host 'Docker Desktop configurado para subir sozinho com o Windows.' -ForegroundColor Green
}

Habilitar-DockerNoInicio $pastaDados

$nomeTarefa = 'FortesDrive - servidor de armazenamento'

# Registra a tarefa que sobe o servidor e o tunel sozinha. Os dois gatilhos
# cobrem os dois jeitos de o computador ser ligado: ao iniciar o Windows e a
# cada entrada na sessao. O gatilho de inicio do Windows exige administrador;
# quando ele nao pode ser criado, a tarefa fica com a entrada na sessao, que e
# o momento em que existe alguem usando o computador (o Docker Desktop depende
# de uma sessao aberta).
function Registrar-Tarefa($gatilhos, $descricao) {
  $acao = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $scriptInicio + '"')
  $ajustes = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
  Register-ScheduledTask -TaskName $nomeTarefa -Action $acao -Trigger $gatilhos -Settings $ajustes -Description $descricao -Force | Out-Null
}

Stop-ScheduledTask -TaskName $nomeTarefa -ErrorAction SilentlyContinue
try {
  Registrar-Tarefa @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME)) 'Sobe o servidor de armazenamento FortesDrive e o tunel ao ligar o Windows e a cada entrada na sessao.'
  Write-Host 'Inicio automatico registrado: ao ligar o Windows e a cada entrada na sessao.' -ForegroundColor Green
} catch {
  Write-Host ('[AVISO] Nao consegui registrar o gatilho de ligar o Windows: ' + $_.Exception.Message) -ForegroundColor Yellow
  try {
    Registrar-Tarefa @((New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME)) 'Sobe o servidor de armazenamento FortesDrive e o tunel a cada entrada na sessao.'
    Write-Host 'Inicio automatico registrado ao entrar na sessao do Windows.' -ForegroundColor Green
    Write-Host 'Para subir tambem quando o computador liga, rode de novo este atalho como administrador.' -ForegroundColor Yellow
  } catch {
    Write-Host ('[AVISO] Nao consegui registrar o inicio automatico: ' + $_.Exception.Message) -ForegroundColor Yellow
    Write-Host 'Rode de novo este atalho com "Executar como administrador" para registrar.' -ForegroundColor Yellow
  }
}

# ---------------------------------------------------------------------
#  6/6 Resumo
# ---------------------------------------------------------------------
Write-Host ''
Write-Host '=====================================================' -ForegroundColor Cyan
if ($localOk -and $publicoOk -and $armazenaOk) {
  Write-Host '  TUDO PRONTO: o servidor responde no computador e na internet.' -ForegroundColor Green
} elseif ($localOk -and -not $armazenaOk) {
  Write-Host '  O gateway responde, mas a pasta de dados nao aceita gravacao: veja as mensagens acima.' -ForegroundColor Red
} elseif ($localOk) {
  Write-Host '  Servidor local OK. Falta o token do tunnel Cloudflare (acima) para o tunel subir.' -ForegroundColor Yellow
} else {
  Write-Host '  O servidor ainda nao respondeu. Detalhes:' -ForegroundColor Red
  Write-Host ('  cd ' + $pasta)
  Write-Host '  docker compose logs gateway'
}
Write-Host '=====================================================' -ForegroundColor Cyan
Write-Host ''
Write-Host ('Hostname fixo do servidor (Cloudflare Tunnel): https://' + $dominioPadrao) -ForegroundColor Cyan
Write-Host 'Docker + Cloudflare Tunnel: nenhum outro tunel e usado pelo FortesDrive.' -ForegroundColor Cyan
Write-Host 'Dashboard do FortesDrive (abra no navegador para comecar a usar):' -ForegroundColor Cyan
Write-Host '  https://fortesdrive.base44.app/drive'
Write-Host 'Na pagina Armazenamento, clique em "Verificar conexao".' -ForegroundColor Cyan
Write-Host ''
Write-Host 'Endereco do servidor (segredo STORAGE_SERVER_URL):' -ForegroundColor Cyan
if ($urlPublica -and $publicoOk) {
  Write-Host ('  ' + $urlPublica)
} elseif ($urlPublica) {
  Write-Host ('  ' + $urlPublica + '  [ainda NAO validado: nao informe no app ate responder o gateway]') -ForegroundColor Yellow
} elseif (Test-Path (Join-Path $pasta 'cloudflare-temp-url.txt')) {
  Write-Host ('  ' + (Ler-TextoUtf8 (Join-Path $pasta 'cloudflare-temp-url.txt')).Trim()) -ForegroundColor Yellow
  Write-Host '  (tunel temporario: este endereco muda a cada subida)' -ForegroundColor Yellow
} else {
  Write-Host '  [pendente] conclua a configuracao do tunel Cloudflare (instrucoes acima)' -ForegroundColor Yellow
}
Write-Host ''
Write-Host 'Tipo de endereco publicado:' -ForegroundColor Cyan
if ($tokenTunel -and $publicoOk) {
  Write-Host '  fixo (tunel nomeado Cloudflare: o endereco nao muda a cada subida)'
} elseif (-not $tokenTunel -and $publicoOk) {
  Write-Host '  temporario (tunel rapido do Cloudflare: o endereco muda a cada subida)' -ForegroundColor Yellow
} else {
  Write-Host '  ainda nao publicado' -ForegroundColor Yellow
}
Write-Host ''
Write-Host 'Segredo do servidor (segredo STORAGE_SIGNING_SECRET):' -ForegroundColor Cyan
Write-Host ('  ' + $segredo)
Write-Host ''
Write-Host 'Nextcloud (armazenamento dos arquivos):' -ForegroundColor Cyan
Write-Host ('  conta: ' + $usuarioNextcloud)
Write-Host ('  senha: ' + $senhaNextcloud)
Write-Host '  A interface web do Nextcloud fica apenas neste computador.'
Write-Host '  Os segredos do Nextcloud ficam no .env e sao reaproveitados nas proximas execucoes.'
Write-Host ''
if ($servidorProvisionado) {
  Write-Host 'Servidor criado pelo app: endereco publico e segredo ja estao ligados a sua conta.' -ForegroundColor Green
  Write-Host 'Nada a copiar: abra a pagina Armazenamento e clique em "Verificar conexao".' -ForegroundColor Green
} else {
  Write-Host 'Se os segredos do app estiverem diferentes destes dois valores,' -ForegroundColor Yellow
  Write-Host 'atualize-os na pagina Secrets e clique em "Verificar conexao" de novo.' -ForegroundColor Yellow
  Write-Host 'Na proxima instalacao, use um codigo de instalacao (pagina Armazenamento)' -ForegroundColor Yellow
  Write-Host 'para o app fazer tudo sozinho, sem copiar segredo nenhum.' -ForegroundColor Yellow
}
Write-Host ''
Write-Host 'Pasta de trabalho do servidor:' -ForegroundColor Cyan
Write-Host ('  ' + $pasta)
Write-Host 'Pasta raiz dos seus arquivos neste computador:' -ForegroundColor Cyan
Write-Host ('  ' + $raiz)
Write-Host 'Pasta dos dados do Nextcloud (usada pelos containers, anotada em data-dir.txt):' -ForegroundColor Cyan
Write-Host ('  ' + $pastaDados)
Write-Host 'Inicio automatico com o Windows:' -ForegroundColor Cyan
Write-Host ('  tarefa "' + $nomeTarefa + '" — sobe ao ligar o Windows e a cada entrada na sessao.')
Write-Host ('  registro de cada subida em ' + (Join-Path $pasta 'iniciar-servidor.log'))
Write-Host ''

# Arquivo opcional na raiz real: passa pelo mesmo sincronizador dos documentos.
# Um envio de teste do gateway nao comprova a sincronizacao da conta.
$criarVerificacao = Read-Host 'Criar um arquivo de verificacao na pasta raiz e sincronizar? [s/N]'
if ($criarVerificacao -match '^(s|sim)$') {
  $nomeVerificacao = 'FortesDrive-verificacao-' + [guid]::NewGuid().ToString() + '.txt'
  $arquivoVerificacao = Join-Path $raiz $nomeVerificacao
  Gravar $arquivoVerificacao ('Verificacao da sincronizacao FortesDrive. Criado em ' + (Get-Date).ToString('s'))
  Write-Host ('Arquivo criado no computador: ' + $arquivoVerificacao) -ForegroundColor Green
  Write-Host 'Aguardando o cliente enviar e confirmar este arquivo na sua conta.' -ForegroundColor Cyan
}

# Abre sempre, inclusive se houver uma instancia na bandeja: o evento de
# segunda instancia aplica a pasta escolhida e solicita uma reconciliacao.
$exeCliente = $null
$candidatosCliente = @(
  (Join-Path $pacote '..\..\FortesDrive.exe'),
  (Join-Path $env:LOCALAPPDATA 'Programs\FortesDrive\FortesDrive.exe'),
  (Join-Path $env:ProgramFiles 'FortesDrive\FortesDrive.exe')
)
foreach ($candidato in $candidatosCliente) {
  if (Test-Path -LiteralPath $candidato) { $exeCliente = (Resolve-Path -LiteralPath $candidato).Path; break }
}
if ($exeCliente) {
  Start-Process -FilePath $exeCliente -ArgumentList '--configuration-complete'
  Write-Host 'FortesDrive aberto. Entre na sua conta para iniciar a sincronizacao bilateral.' -ForegroundColor Green
} else {
  Write-Host '[AVISO] Cliente nao encontrado. Abra o FortesDrive pelo menu Iniciar.' -ForegroundColor Yellow
}

# Fim da instalacao: o dashboard e onde este servidor aparece conectado.
try {
  Start-Process 'https://fortesdrive.base44.app/drive'
  Write-Host 'Dashboard aberto no navegador: entre na sua conta e comece a usar o FortesDrive.' -ForegroundColor Green
} catch {
  Write-Host 'Abra o dashboard no navegador: https://fortesdrive.base44.app/drive' -ForegroundColor Yellow
}

exit 0