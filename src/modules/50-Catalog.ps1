# ==============================================================================
# BUILT-IN CATALOG
# ==============================================================================
#{EmbeddedCatalogJson}

function Get-SelectedCatalog {
    if ([string]::IsNullOrWhiteSpace($CatalogPath)) { return Read-AppCatalog -Json $EmbeddedCatalogJson }
    return Read-AppCatalog -Path $CatalogPath
}
$CatalogLabel = if ([string]::IsNullOrWhiteSpace($CatalogPath)) { (T 'built in (v{0})' $ScriptVersion) } else { $CatalogPath }

