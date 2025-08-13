terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      # OS diskte public access'i kapatmak için azurerm v3.x gerekli
      version = "~>3.0"
    }
    azuread = {
      source = "hashicorp/azuread"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
  client_id       = var.client_id
  client_secret   = var.client_secret
  tenant_id       = var.tenant_id
}

resource "random_integer" "random_int" {
  min = 1
  max = 50000
}

data "azurerm_subnet" "subnet" {
  name                 = var.virtual_network_subnet
  virtual_network_name = var.virtual_network_name
  resource_group_name  = var.virtual_network_subnet_rg
}

data "azurerm_shared_image_version" "custom" {
  name                = var.custom_image_version
  image_name          = var.custom_image_name
  gallery_name        = var.image_gallery_name
  resource_group_name = var.image_gallery_resource_group
}

data "azurerm_network_security_group" "security_group" {
  name                = var.network_security_group
  resource_group_name = var.resource_group
}

resource "azurerm_network_interface" "nic" {
  count               = var.vm_count
  name                = "${var.vm_name}${count.index}${random_integer.random_int.result}"
  location            = var.location
  resource_group_name = var.resource_group

  ip_configuration {
    name                          = "webipconfig${count.index}"
    subnet_id                     = data.azurerm_subnet.subnet.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_security_group_association" "security_group_association" {
  count = var.vm_count

  network_interface_id      = azurerm_network_interface.nic[count.index].id
  network_security_group_id = data.azurerm_network_security_group.security_group.id
}

# --- YENİ: OS diskleri ayrı managed disk olarak oluştur ---
# SIG (Shared Image Gallery) sürümünden üret, public access'i kapat.
resource "azurerm_managed_disk" "osdisk" {
  count               = var.vm_count
  name                = "${var.vm_name}${count.index}${random_integer.random_int.result}-osdisk"
  location            = var.location
  resource_group_name = var.resource_group
  storage_account_type = "Premium_LRS"

  # OS diskini Shared Image Gallery sürümünden oluşturuyoruz
  create_option              = "FromImage"
  gallery_image_reference_id = data.azurerm_shared_image_version.custom.id

  # İmaj Windows olduğu için (os_profile_windows_config kullandığın için) Windows seçtik.
  # Linux imaj kullanıyorsan "Linux" yap.
  os_type = "Windows"

  # --- Policy uyumlu: Public erişim kapalı ---
  public_network_access_enabled = false       # Public internet erişimini kapat
  network_access_policy         = "DenyAll"   # Import/Export erişimini tamamen kapat
  # Eğer Private Link kullanacaksan:
  # network_access_policy = "AllowPrivate"
  # disk_access_id        = azurerm_disk_access.this.id
}

resource "azurerm_virtual_machine" "vm" {
  count                = var.vm_count
  name                 = "${var.vm_name}${count.index}${random_integer.random_int.result}"
  location             = var.location
  resource_group_name  = var.resource_group
  vm_size              = var.vm_size
  network_interface_ids = [element(azurerm_network_interface.nic.*.id, count.index)]

  delete_os_disk_on_termination = true

  # >>> OS disk artık ayrı oluşturulduğu için bu blok KALDIRILDI <<<
  # storage_image_reference {
  #   id = data.azurerm_shared_image_version.custom.id
  # }

  # Ayrı oluşturulan managed diski VM'e tak
  storage_os_disk {
    name            = azurerm_managed_disk.osdisk[count.index].name
    create_option   = "Attach"
    managed_disk_id = azurerm_managed_disk.osdisk[count.index].id
    caching         = "ReadWrite"
    # VM tarafında da OS tipini disk ile tutarlı verelim
    os_type         = "Windows"    # Linux imaj ise "Linux"
  }

  os_profile {
    computer_name  = "${var.vm_name}${count.index}${random_integer.random_int.result}"
    admin_username = var.admin_username
    admin_password = var.admin_password
  }

  os_profile_windows_config {
    provision_vm_agent = true
  }
}

resource "azurerm_virtual_machine_extension" "domainjoinext" {
  count                = var.vm_count
  name                 = "join-domain"
  virtual_machine_id   = element(azurerm_virtual_machine.vm.*.id, count.index)
  publisher            = "Microsoft.Compute"
  type                 = "JsonADDomainExtension"
  type_handler_version = "1.3"
  depends_on           = [azurerm_virtual_machine.vm]

  settings = <<SETTINGS
    {
      "Name": "${var.domain}",
      "OUPath": "${var.oupath}",
      "User": "${var.domainuser}",
      "Restart": "true",
      "Options": "3"
    }
SETTINGS

  protected_settings = <<PROTECTED_SETTINGS
    {
      "Password": "${var.domainpassword}"
    }
PROTECTED_SETTINGS
}

resource "azurerm_virtual_machine_extension" "registersessionhost" {
  count                        = var.vm_count
  name                         = "registersessionhost"
  virtual_machine_id           = element(azurerm_virtual_machine.vm.*.id, count.index)
  publisher                    = "Microsoft.Powershell"
  type                         = "DSC"
  type_handler_version         = "2.73"
  auto_upgrade_minor_version   = true
  depends_on                   = [azurerm_virtual_machine_extension.domainjoinext]

  settings = <<SETTINGS
    {
      "ModulesUrl": "${var.artifactslocation}",
      "ConfigurationFunction" : "Configuration.ps1\\AddSessionHost",
      "Properties": {
        "hostPoolName": "${var.hostpoolname}",
        "registrationInfoToken": "${var.regtoken}"
      }
    }
SETTINGS
}
