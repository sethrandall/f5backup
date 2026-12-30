<?php
// use Pest lib
require_once '/opt/f5backup/ui/include/PestJSON.php';

//Start DB writes
$dbcore->beginTransaction();
try {
   // Update Device Status
   if ($status != $_POST["device_status"]) {
      $sth = $dbcore->prepare("UPDATE DEVICE SET IS_ENABLED = ? WHERE ID = ?");
      $sth->bindParam(1,$_POST["device_status"]); 
      $sth->bindParam(2,$ID);
      $sth->execute();
      $post++;
      $updates .= '"Device Status" ';
   };

   // Update backup user
   if ($user != $_POST["user"]) {
      $sth = $dbcore->prepare("UPDATE BACKUP_USER SET USERNAME = ? WHERE ID = ?");
      $sth->bindParam(1,$_POST["user"]); 
      $sth->bindParam(2,$ID);
      $sth->execute();
      $post++;
      $updates .= '"Device User Name" ';
   };

   // Update password
   if ( $_POST["password"] != "nochange" ) {
      // do passwords match ?
      if ($_POST["password"] != $_POST["password2"]) {
         throw new Exception('"Device User Passwords do not match!'); 
      };
      
      // Get encrypted password string
      $pest = new PestJSON('http://127.0.0.1:5380');
      $data = array('string' => $_POST["password"] );
      $pass = $pest->post('/api/v1.0/crypto/encrypt/',$data);
      $pass = $pass['result'];

      // insert into DB
      $sth = $dbcore->prepare("UPDATE DEVICE SET PASSWD = ? WHERE ID = ?");
      $sth->bindParam(1,$pass); 
      $sth->bindParam(2,$ID);
      $sth->execute();

      $post++;
      $updates .= '"Device User Password"';
   };
   //Reset vars to new (or keep as old) values
   // If exception happens on any item new values  
   // will get thrown out (never makes it here)
   $user = $_POST["user" ];
   $status = $_POST["device_status"];
   $dbcore->commit();
} catch (Exception $e) {
   if ($dbcore->inTransaction()) {$dbcore->rollBack();}
   $error = $e->getMessage();
};
?>
