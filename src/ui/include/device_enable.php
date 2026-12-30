<?php
$title = "Enable/Disable Device";

# Make device array
$sth = $dbcore->query("SELECT NAME,ID FROM DEVICES ORDER BY NAME");
$sth->execute();      
foreach ($sth->fetchAll() as $dev) {
   $devarray[$dev['ID']] = $dev['NAME'];
};

// Enable or Disable Device
foreach ($_GET["id"] as $i) {
   // Is input numeric ?
   if (is_numeric($i)) {
      switch ( $_GET["page"] ) {
         case "Enable":
            //Enable device in DB
            $sth = $dbcore->prepare("UPDATE DEVICES SET IS_ENABLED = 1 WHERE ID = ?");
            $sth->bindValue(1,$i); 
            $sth->execute();
            $contents .= "\t<p>Devices have been updated. </p>\n\t<ul>\n";
            break;
         case "Disable":
            //Disable device in DB
            $sth = $dbcore->prepare("UPDATE DEVICES SET IS_ENABLED = 0 WHERE ID = ?");
            $sth->bindValue(1,$i); 
            $sth->execute();
            $contents .= "\t<p>Devices have been updated. </p>\n\t<ul>\n";
            break;
      }
   };
};
#$contents .= "\t</ul>";


?>