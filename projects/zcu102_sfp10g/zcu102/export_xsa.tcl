# Export the implemented ZCU102 10G design, bitstream included, for PetaLinux.
open_project ./sfp10g_zcu102.xpr
open_run impl_1
write_hw_platform -fixed -include_bit -force -file ./sfp10g_zcu102.xsa
