{-# LANGUAGE GADTs #-}
module Language.Two.AST
    ( Control (..)
    , Object (..)
    , Pattern (..)
    , Var (..))
where

import qualified Data.Sequence as Sequence
import Data.Sequence
    (Seq (..))

import Data.List (intercalate)
import Data.Foldable (toList)

import Language.Two.TypeClasses
    ( Representable (..) )


data Object where
    -- 1, 2, 3, ...
    OInt :: Int -> Object
    -- [ a, b ... ]
    OSeq :: Seq Object -> Object
    -- :x
    OSym :: String -> Int -> Object
    deriving (Eq, Show)


data Var where
    -- ?x
    Logical :: String -> Var
    -- !x
    Mutable :: String -> Var
    -- @x/y
    Special :: String -> String -> Var
    deriving (Eq, Ord, Show)


data Pattern where
    -- p . p
    PCat :: Pattern -> Pattern -> Pattern
    -- 1
    PInt :: Int -> Pattern
    -- %x
    -- PRef :: String -> Pattern
    -- [ p, p ... ]
    PSeq :: Seq Pattern -> Pattern
    -- :x
    PSym :: String -> Pattern
    -- @x/y, ?x, !x
    PVar :: Var -> Pattern
    deriving (Eq, Show)


data Control where
    -- a b ...
    CAll :: Control -> Control -> Control
    -- a | b | ...
    CAny :: Control -> Control -> Control
    -- name { ... }
    CDef :: String -> Control -> Control
    -- exe name
    CExe :: String -> Control
    -- get p
    CGet :: Pattern -> Control
    -- { ... }
    CNew :: Control -> Int -> Control
    -- nop p
    CNop :: Pattern -> Control
    -- a ; b
    COne :: Control -> Control -> Control
    -- set p
    CSet :: Pattern -> Control
    -- req "file.two"
    CReq :: String -> Control
    -- %x p
    -- CRef :: String -> Pattern -> Control a
    deriving (Eq, Show)
    

instance Representable Object where
    repr :: Object -> String
    repr (OInt i) = show i
    repr (OSeq xs) = "[" ++ contents ++ "]"
        where
            contents = intercalate ", " . map repr $ toList xs
    repr (OSym s i) = ":" ++ s ++ "#" ++ show i
    

instance Representable Var where
    repr :: Var -> String
    repr (Logical s) = "?" ++ s
    repr (Mutable s) = "!" ++ s
    repr (Special s t) = "@" ++ s ++ "/" ++ t